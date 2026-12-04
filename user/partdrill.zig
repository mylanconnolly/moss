//! The partition drill (profile blk, after the block drill), in two
//! steps because the second is wired by init from the table the first
//! writes:
//!   1 "make"  — holds the whole disk: writes a table with two
//!               partitions and marks the sectors at their edges.
//!   2 "check" — given each partition by its unit file (`part: N`) and
//!               the whole disk to look underneath: a partition's
//!               sector 0 is its own first, its last is writable and
//!               lands where the table says, one past it is refused; two
//!               partitions' rings run at once; a channel derived from a
//!               partition is held inside it; a channel let go is
//!               forgotten by the driver; and the table is still
//!               read with its first header destroyed.

const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const parttable = mosslib.parttable;
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("partdrill"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

const p0: parttable.Part = .{ .type = parttable.type_boot, .id = @splat(0xb0), .first = 2048, .sectors = 4096, .name = parttable.named("boot") };
const p1: parttable.Part = .{ .type = parttable.type_moss, .id = @splat(0x05), .first = 8192, .sectors = 8192, .name = parttable.named("moss") };

var log_h: u64 = 0;
/// The unit's arg, second byte: which disk this run is on, for its last line.
var which_disk: u64 = 0;

/// Room for a table's entries in one request.
const buf_pages = parttable.entries_bytes / 4096;

/// One channel to (part of) the disk, with the buffer set up on it.
const Disk = struct {
    chan: u64,
    buf: [*]u8,
    ring: ?*shared.RingBuf = null,
    sq: u64 = 0,
    cq: u64 = 0,

    fn open(chan: u64) Disk {
        if (chan == 0) fail("a disk channel is missing");
        const s = usys.shmCreate(buf_pages);
        if (s.err != .ok) fail("no buffer");
        const m = usys.shmMap(s.data[0]);
        if (m.err != .ok) fail("no buffer");
        switch (usys.callTyped(shared.BlkReq, shared.BlkResp, chan, .setup, s.data[0])) {
            .ok => {},
            .err => fail("setup refused"),
        }
        return .{ .chan = chan, .buf = @ptrFromInt(m.data[0]) };
    }

    fn call(d: *const Disk, req: shared.BlkReq) shared.BlkResp {
        return switch (usys.callTyped(shared.BlkReq, shared.BlkResp, d.chan, req, 0)) {
            .ok => |rep| rep,
            .err => fail("the driver did not answer"),
        };
    }

    fn capacity(d: *const Disk) u64 {
        return switch (d.call(.capacity)) {
            .capacity => |c| c.sectors,
            else => fail("no capacity"),
        };
    }

    /// A sector filled with a byte that says which sector it is.
    fn mark(d: *const Disk, sector: u64, byte: u8) void {
        @memset(d.buf[0..512], byte);
        if (d.call(.{ .write = .{ .sector = sector, .off = 0, .count = 1 } }) != .ok) fail("a write inside the run was refused");
    }

    fn expect(d: *const Disk, sector: u64, byte: u8, what: []const u8) void {
        @memset(d.buf[0..512], 0);
        if (d.call(.{ .read = .{ .sector = sector, .off = 0, .count = 1 } }) != .ok) fail("a read inside the run was refused");
        for (d.buf[0..512]) |b| {
            if (b != byte) fail(what);
        }
    }

    fn refused(d: *const Disk, sector: u64, count: u64, what: []const u8) void {
        if (d.call(.{ .read = .{ .sector = sector, .off = 0, .count = count } }) == .ok) fail(what);
        if (d.call(.{ .write = .{ .sector = sector, .off = 0, .count = count } }) == .ok) fail(what);
    }

    fn derive(d: *const Disk, first: u64, count: u64) u64 {
        return switch (usys.callTypedCap(shared.BlkReq, shared.BlkResp, d.chan, .{ .derive = .{ .first = first, .count = count } }, 0)) {
            .ok => |ok| if (ok.rep == .ok) ok.cap else 0,
            .err => 0,
        };
    }

    fn openRing(d: *Disk) void {
        const rs = usys.shmCreate(1);
        if (rs.err != .ok) fail("no ring");
        const rm = usys.shmMap(rs.data[0]);
        if (rm.err != .ok) fail("no ring");
        d.ring = @ptrFromInt(rm.data[0]);
        d.ring.?.init();
        const cq = usys.notifyCreate();
        if (cq.err != .ok) fail("no bell");
        d.cq = cq.data[0];
        if (d.callCap(.ring_setup, rs.data[0]) != 0) fail("ring setup handed a cap back");
        d.sq = d.callCap(.ring_sq_bell, 0);
        if (d.sq == 0) fail("the driver handed no submission bell");
        _ = d.callCap(.ring_cq_bell, d.cq);
    }

    fn callCap(d: *const Disk, req: shared.BlkReq, cap: u64) u64 {
        return switch (usys.callTypedCap(shared.BlkReq, shared.BlkResp, d.chan, req, cap)) {
            .ok => |ok| ok.cap,
            .err => fail("ring setup refused"),
        };
    }

    fn submit(d: *const Disk, id: u64, req: shared.BlkReq) void {
        if (!d.ring.?.sqPush(.{ .id = id, .words = shared.encodeMsg(shared.BlkReq, req) })) fail("ring full");
    }

    /// The next completion: was it `id`, and did it succeed?
    fn completed(d: *const Disk, id: u64) bool {
        var e: shared.RingEntry = undefined;
        while (!d.ring.?.cqPop(&e)) _ = usys.notifyWait(d.cq);
        if (e.id != id) fail("a completion for another request");
        const resp = shared.decodeMsg(shared.BlkResp, e.words) orelse fail("a completion that is no answer");
        return resp == .ok;
    }
};

export fn umain(log: u64, chan_h: u64, role: u64) callconv(.c) noreturn {
    log_h = log;
    const setup = boot.take(chan_h);
    which_disk = (role >> 8) & 0xff;
    switch (role & 0xff) {
        1 => make(setup.cap(.disk)),
        2 => check(setup.capAt(.disk, 0), setup.capAt(.disk, 1), setup.capAt(.disk, 2), setup.capAt(.disk, 3), setup.capAt(.disk, 4)),
        else => usys.exit(250),
    }
}

/// A channel of this program's own to all of `chan`'s run: the driver's
/// channel is also the partition service's and init's.
fn own(chan: u64) Disk {
    if (chan == 0) fail("the whole disk was not given");
    const probe: Disk = .{ .chan = chan, .buf = undefined };
    const mine = probe.derive(0, probe.capacity());
    if (mine == 0) fail("deriving the whole run was refused");
    return Disk.open(mine);
}

fn make(whole_chan: u64) noreturn {
    const whole = own(whole_chan);
    const sectors = whole.capacity();
    var img: parttable.Image = undefined;
    parttable.build(&img, &.{ p0, p1 }, @splat(0xd1), sectors) catch fail("the table does not fit the disk");
    const P = parttable.Place;
    put(&whole, 0, &img.protective);
    put(&whole, 1, &img.primary);
    put(&whole, P.primaryEntries(), &img.entries);
    put(&whole, P.backupEntries(sectors), &img.entries);
    put(&whole, P.backupHeader(sectors), &img.backup);
    whole.mark(p0.first, 0xa0);
    whole.mark(p1.first, 0xb0);
    whole.mark(p1.first - 1, 0xc0);
    whole.mark(p1.first + p1.sectors, 0xd0);
    _ = usys.log(log_h, "partdrill: a table with two partitions written, and their edges marked");
    usys.exit(0);
}

fn put(d: *const Disk, sector: u64, bytes: []const u8) void {
    @memcpy(d.buf[0..bytes.len], bytes);
    if (d.call(.{ .write = .{ .sector = sector, .off = 0, .count = bytes.len / 512 } }) != .ok) fail("writing the table failed");
}

fn partInfo(parts: u64, index: u64) ?shared.PartResp {
    return switch (usys.callTyped(shared.PartReq, shared.PartResp, parts, .{ .info = .{ .index = index } }, 0)) {
        .ok => |rep| rep,
        .err => null,
    };
}

fn check(c1: u64, c0: u64, whole_chan: u64, parts: u64, by_root: u64) noreturn {
    var part1 = Disk.open(c1);
    var part0 = Disk.open(c0);
    const whole = own(whole_chan);

    // The partition the boot's arguments name (`root=` partition 1's
    // GUID; the runner passes it) is found by init on whichever disk
    // has it. Only the virtio disk's run is given one.
    if (by_root != 0) {
        const named = Disk.open(by_root);
        if (named.capacity() == whole.capacity()) {
            // A row that shares this profile without the argument: the
            // give was its stand-in, the whole disk. Nothing to check.
        } else {
            if (named.capacity() != p1.sectors) fail("the partition named at boot is not partition 1");
            named.expect(0, 0xb0, "the partition named at boot does not start where partition 1 does");
            _ = usys.log(log_h, "partdrill: the partition named at boot (root=) was found by its GUID");
        }
    } else if (which_disk == 0) fail("the partition named at boot was not given");

    // Each is its partition's size and starts at its partition.
    if (part0.capacity() != p0.sectors or part1.capacity() != p1.sectors) fail("a partition is not the size the table gives");
    part0.expect(0, 0xa0, "partition 0's first sector is not the table's");
    part1.expect(0, 0xb0, "partition 1's first sector is not the table's");

    // The last sector is the partition's; the ones either side are not
    // touched by writing it, and not reachable.
    part1.mark(p1.sectors - 1, 0xe0);
    whole.expect(p1.first + p1.sectors - 1, 0xe0, "a partition's last sector landed elsewhere");
    whole.expect(p1.first + p1.sectors, 0xd0, "the sector after a partition changed");
    whole.expect(p1.first - 1, 0xc0, "the sector before a partition changed");
    part1.refused(p1.sectors, 1, "the sector after a partition was reachable");
    part1.refused(p1.sectors - 1, 2, "a run crossing a partition's end was allowed");
    part1.refused(std.math.maxInt(u64), 1, "a sector number that wraps was allowed");
    part1.refused(std.math.maxInt(u64) - p1.first + 1, 1, "a sector number that wraps to the table was allowed");
    whole.expect(p1.first + p1.sectors, 0xd0, "a refused write was made");

    // Two partitions' rings at once, one bell rung for both.
    part0.openRing();
    part1.openRing();
    @memset(part0.buf[0..512], 0x50);
    @memset(part1.buf[0..512], 0x51);
    part0.submit(7, .{ .write = .{ .sector = 5, .off = 0, .count = 1 } });
    part1.submit(8, .{ .write = .{ .sector = 5, .off = 0, .count = 1 } });
    _ = usys.notifySignal(part0.sq, 1);
    if (!part0.completed(7) or !part1.completed(8)) fail("a ring write inside a partition failed");
    whole.expect(p0.first + 5, 0x50, "partition 0's ring write landed elsewhere");
    whole.expect(p1.first + 5, 0x51, "partition 1's ring write landed elsewhere");
    // Over a ring the run holds too, and a refused entry is answered.
    part0.submit(9, .{ .write = .{ .sector = p0.sectors, .off = 0, .count = 1 } });
    _ = usys.notifySignal(part0.sq, 1);
    if (part0.completed(9)) fail("a ring write past a partition's end was made");
    whole.expect(p0.first + p0.sectors, 0, "a refused ring write was made");

    // A channel derived from a partition is inside it.
    if (part1.derive(p1.sectors - 2, 3) != 0) fail("a channel past its maker's run was derived");
    if (part1.derive(0, 0) != 0) fail("an empty channel was derived");
    const sub_chan = part1.derive(10, 5);
    const sub = Disk.open(sub_chan);
    if (sub.capacity() != 5) fail("a derived channel is not the size asked");
    sub.mark(0, 0xf0);
    whole.expect(p1.first + 10, 0xf0, "a derived channel's write landed elsewhere");
    sub.refused(5, 1, "the sector after a derived channel was reachable");
    _ = usys.capDrop(sub_chan);

    // A channel let go is forgotten: more are made and dropped here
    // than the driver holds at once.
    for (0..40) |_| {
        const c = part1.derive(0, 1);
        if (c == 0) fail("the driver ran out of clients: a dropped channel was not forgotten");
        _ = usys.capDrop(c);
    }

    // The service says what each partition is, and with the table at
    // the front of the disk destroyed it answers from the copy at the
    // end.
    for (0..2) |_| {
        const first_part = partInfo(parts, 0) orelse fail("the partition service did not answer");
        const second_part = partInfo(parts, 1) orelse fail("the partition service did not answer");
        if (first_part != .info or first_part.info.kind != @intFromEnum(parttable.Kind.boot) or first_part.info.first != p0.first or first_part.info.sectors != p0.sectors) fail("partition 0 is not described as written");
        if (second_part != .info or second_part.info.kind != @intFromEnum(parttable.Kind.moss) or second_part.info.first != p1.first or second_part.info.sectors != p1.sectors) fail("partition 1 is not described as written");
        const third_part = partInfo(parts, 2) orelse fail("the partition service did not answer");
        if (third_part != .refused) fail("an unused slot was described");
        @memset(whole.buf[0..512], 0);
        if (whole.call(.{ .write = .{ .sector = 1, .off = 0, .count = 1 } }) != .ok) fail("the table's header could not be overwritten");
    }

    _ = usys.log(log_h, switch (which_disk) {
        1 => "partdrill: PASS (the card) — the same, on the SD card",
        2 => "partdrill: PASS (nvme) — the same, on the NVMe drive",
        else => "partdrill: PASS — two partitions given by their unit file, each held to its own sectors over both transports",
    });
    usys.exit(0);
}

fn fail(what: []const u8) noreturn {
    var line: [160]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&line, "partdrill: FAIL: {s}", .{what}) catch "partdrill: FAIL");
    usys.exit(1);
}
