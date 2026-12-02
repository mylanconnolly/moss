//! The block protocol's serving side, for every disk driver: who the
//! clients are, which sectors each may touch, and where each one's
//! buffer and ring are. A driver keeps only its device: it calls
//! `receive` on what its channel delivers and is handed back the reads
//! and writes to carry out, already checked and already in the disk's
//! own sector numbers.
//!
//! A client is a channel badge. Badge 0 is the driver's own channel and
//! is the whole disk; every other badge was made by `derive` and names
//! a run of sectors inside its maker's. Nothing a client sends can name
//! a sector outside its run: the run comes from the badge, which the
//! kernel attaches, and the sector in a message is counted from the
//! run's start. A partition is such a channel (see `parts.zig`).
//!
//! Each client has its own buffer window, ring and completion bell.
//! The submission bell is one notification for all of them, the
//! driver's, bound to its thread so it interrupts `recv`: a thread can
//! be bound to one notification only. A client that rings it without
//! cause costs the driver a look at each ring.

const shared = @import("shared");
const usys = @import("usys.zig");

pub const max_clients = 12;

pub const Client = struct {
    live: bool = false,
    /// The run, in the disk's sectors.
    first: u64 = 0,
    count: u64 = 0,
    shm_va: u64 = 0,
    shm_len: u64 = 0,
    ring: ?*shared.RingBuf = null,
    cq_bell: u64 = 0,
    /// A completion was pushed since the bell was last rung.
    cq_dirty: bool = false,

    /// Where `off` of the client's buffer is in this program.
    pub fn window(c: *const Client, off: u64) [*]u8 {
        return @ptrFromInt(c.shm_va + off);
    }
};

pub const Op = enum { read, write, flush };

/// A request for the device. `sector` is the disk's.
pub const Io = struct {
    client: *Client,
    op: Op,
    sector: u64 = 0,
    off: u64 = 0,
    count: u64 = 0,
    /// The ring entry's id; unused for a channel request.
    id: u64 = 0,
};

pub var clients: [max_clients]Client = @splat(.{});
var work_bell: u64 = 0;
var rr: usize = 0;

/// Once, when the driver knows its disk's size.
pub fn init(disk_sectors: u64) void {
    clients[0] = .{ .live = true, .first = 0, .count = disk_sectors };
    const n = usys.notifyCreate();
    if (n.err != .ok) usys.exit(171);
    work_bell = n.data[0];
    if (usys.notifyBind(work_bell) != .ok) usys.exit(171);
}

/// `recv` returned interrupted: clear the bell, or it reports
/// interrupted forever. The driver then serves the rings.
pub fn bellRang() void {
    _ = usys.notifyWait(work_bell);
}

/// One delivery from the driver's channel (not `interrupted`, not
/// `peer_dead`: those are the driver's). Everything about clients is
/// answered here. A read, write or flush comes back for the driver to
/// do; it answers the caller with `reply`.
pub fn receive(chan_h: u64, r: usys.IpcResult) ?Io {
    if (r.err == .client_dead) {
        if (r.badge != 0 and r.badge < max_clients) forget(&clients[r.badge]);
        return null;
    }
    const c: *Client = if (r.badge < max_clients and clients[r.badge].live) &clients[r.badge] else {
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        reply(chan_h, err(5));
        return null;
    };
    const req = shared.decodeMsg(shared.BlkReq, r.data) orelse {
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        reply(chan_h, err(6));
        return null;
    };
    switch (req) {
        .setup => {
            if (r.cap != 0) {
                const m = usys.shmMap(r.cap);
                if (m.err == .ok) {
                    // A restarted client's window replaces the old.
                    if (c.shm_va != 0) _ = usys.shmUnmap(c.shm_va);
                    c.shm_va = m.data[0];
                    c.shm_len = m.data[1] * 4096;
                }
                _ = usys.capDrop(r.cap);
            }
            reply(chan_h, .ok);
        },
        .ring_setup => {
            if (r.cap != 0) {
                const m = usys.shmMap(r.cap);
                if (m.err == .ok) {
                    if (c.ring) |old| _ = usys.shmUnmap(@intFromPtr(old));
                    c.ring = @ptrFromInt(m.data[0]);
                }
                _ = usys.capDrop(r.cap);
            }
            reply(chan_h, .ok);
        },
        .ring_sq_bell => {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTyped(shared.BlkResp, chan_h, .ok, work_bell);
        },
        .ring_cq_bell => {
            if (r.cap != 0) {
                if (c.cq_bell != 0) _ = usys.capDrop(c.cq_bell);
                c.cq_bell = r.cap;
            }
            reply(chan_h, .ok);
        },
        .capacity => reply(chan_h, .{ .capacity = .{ .sectors = c.count } }),
        .derive => |q| {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            if (q.count == 0 or q.first >= c.count or q.count > c.count - q.first) {
                reply(chan_h, err(4));
                return null;
            }
            const badge = for (clients[1..], 1..) |*k, i| {
                if (!k.live) break i;
            } else {
                reply(chan_h, err(7));
                return null;
            };
            const minted = usys.chanMint(chan_h, badge);
            if (minted.err != .ok) {
                reply(chan_h, err(7));
                return null;
            }
            clients[badge] = .{ .live = true, .first = c.first + q.first, .count = q.count };
            _ = usys.replyTyped(shared.BlkResp, chan_h, .ok, minted.data[1]);
            _ = usys.capDrop(minted.data[1]);
        },
        .read => |io| return checked(chan_h, c, .read, io.sector, io.off, io.count),
        .write => |io| return checked(chan_h, c, .write, io.sector, io.off, io.count),
        .flush => return .{ .client = c, .op = .flush },
    }
    return null;
}

fn checked(chan_h: u64, c: *Client, op: Op, sector: u64, off: u64, count: u64) ?Io {
    const code = fault(c, sector, off, count);
    if (code != 0) {
        reply(chan_h, err(code));
        return null;
    }
    return .{ .client = c, .op = op, .sector = c.first + sector, .off = off, .count = count };
}

/// 0 when the request is inside the client's buffer (the window it
/// ACTUALLY mapped, so a client granting one page cannot steer the
/// driver past it) and inside its run.
fn fault(c: *const Client, sector: u64, off: u64, count: u64) u64 {
    if (c.shm_va == 0) return 1;
    if (count < 1 or count > shared.blk_max_sectors or off % 512 != 0 or
        off > c.shm_len or count * 512 > c.shm_len - off) return 3;
    if (sector >= c.count or count > c.count - sector) return 4;
    return 0;
}

/// The next submitted ring entry of any client, taking the clients in
/// turn so one busy ring does not starve the others. An entry that is
/// not a read or write inside its client's run is completed with an
/// error here and never seen by the driver.
pub fn nextRing() ?Io {
    var tried: usize = 0;
    while (tried < max_clients) {
        const c = &clients[rr];
        const rb = if (c.live) c.ring else null;
        var e: shared.RingEntry = undefined;
        if (rb == null or !rb.?.sqPop(&e)) {
            rr = (rr + 1) % max_clients;
            tried += 1;
            continue;
        }
        // An entry was taken from this client: the next call starts at
        // the client after it.
        rr = (rr + 1) % max_clients;
        tried = 0;
        const req = shared.decodeMsg(shared.BlkReq, e.words) orelse {
            complete(c, e.id, err(6));
            continue;
        };
        const io: struct { op: Op, sector: u64, off: u64, count: u64 } = switch (req) {
            .read => |q| .{ .op = .read, .sector = q.sector, .off = q.off, .count = q.count },
            .write => |q| .{ .op = .write, .sector = q.sector, .off = q.off, .count = q.count },
            else => {
                complete(c, e.id, err(6));
                continue;
            },
        };
        const code = fault(c, io.sector, io.off, io.count);
        if (code != 0) {
            complete(c, e.id, err(code));
            continue;
        }
        return .{ .client = c, .op = io.op, .sector = c.first + io.sector, .off = io.off, .count = io.count, .id = e.id };
    }
    return null;
}

/// A ring entry's answer. `ringBells` tells the clients afterwards.
pub fn complete(c: *Client, id: u64, resp: shared.BlkResp) void {
    const rb = c.ring orelse return;
    _ = rb.cqPush(.{ .id = id, .words = shared.encodeMsg(shared.BlkResp, resp) });
    c.cq_dirty = true;
}

/// One doorbell for each client with completions since the last call.
pub fn ringBells() void {
    for (&clients) |*c| {
        if (!c.cq_dirty) continue;
        c.cq_dirty = false;
        if (c.cq_bell != 0) _ = usys.notifySignal(c.cq_bell, 1);
    }
}

pub fn reply(chan_h: u64, resp: shared.BlkResp) void {
    _ = usys.replyTyped(shared.BlkResp, chan_h, resp, 0);
}

pub fn err(code: u64) shared.BlkResp {
    return .{ .io_err = .{ .code = code } };
}

/// The last cap to a derived channel died. A driver is at its `recv`
/// when it learns this, with nothing of the client's in flight.
fn forget(c: *Client) void {
    if (!c.live) return;
    if (c.shm_va != 0) _ = usys.shmUnmap(c.shm_va);
    if (c.ring) |rb| _ = usys.shmUnmap(@intFromPtr(rb));
    if (c.cq_bell != 0) _ = usys.capDrop(c.cq_bell);
    c.* = .{};
}
