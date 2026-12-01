//! A block device made of memory: the block protocol (both transports,
//! as the virtio-blk driver serves it) over 32 MB of this program's own
//! pages. For a machine with no storage driver yet — the Raspberry Pi 5
//! before its NVMe and SD drivers exist — so that the filesystem, the
//! program store and everything above them run unchanged; and later the
//! natural home of an installer's own system. Nothing survives a reboot:
//! mossfs formats the empty "disk" at every boot, as it does a blank
//! image under QEMU.

const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("ramblk"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

/// 32 MB, the size of the drills' disk images: the program store plus
/// room for a home. In .bss, so a page costs memory when first written.
const disk_bytes = 32 << 20;
const sectors: u64 = disk_bytes / 512;
var disk: [disk_bytes]u8 align(4096) = undefined;

var shm_va: u64 = 0;
var shm_len: u64 = 0;
var ring: ?*shared.RingBuf = null;
var sq_bell_h: u64 = 0;
var cq_bell: u64 = 0;

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    _ = boot.take(chan_h);
    _ = usys.log(log_h, "ramblk: a 32 MB disk in memory, serving both transports; nothing on it survives a reboot");

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            // Submission doorbell: clear the latched bits (or recv will
            // report interrupted forever), then drain the ring.
            if (sq_bell_h != 0) _ = usys.notifyWait(sq_bell_h);
            serveRing();
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) usys.exit(175);
        const req = shared.decodeMsg(shared.BlkReq, r.data) orelse continue;
        switch (req) {
            .setup => {
                if (r.cap != 0) {
                    const m = usys.shmMap(r.cap);
                    if (m.err == .ok) {
                        if (shm_va != 0) _ = usys.shmUnmap(shm_va); // a restarted client's window replaces the old
                        shm_va = m.data[0];
                        shm_len = m.data[1] * 4096;
                    }
                    _ = usys.capDrop(r.cap);
                }
                _ = usys.replyTyped(shared.BlkResp, chan_h, .ok, 0);
            },
            .ring_setup => {
                if (r.cap != 0) {
                    const m = usys.shmMap(r.cap);
                    if (m.err == .ok) ring = @ptrFromInt(m.data[0]);
                }
                _ = usys.replyTyped(shared.BlkResp, chan_h, .ok, 0);
            },
            .ring_sq_bell => {
                if (r.cap != 0) {
                    sq_bell_h = r.cap;
                    _ = usys.notifyBind(r.cap);
                }
                _ = usys.replyTyped(shared.BlkResp, chan_h, .ok, 0);
            },
            .ring_cq_bell => {
                if (r.cap != 0) cq_bell = r.cap;
                _ = usys.replyTyped(shared.BlkResp, chan_h, .ok, 0);
            },
            .capacity => _ = usys.replyTyped(shared.BlkResp, chan_h, .{ .capacity = .{ .sectors = sectors } }, 0),
            .read => |io| _ = usys.replyTyped(shared.BlkResp, chan_h, transfer(.read, io.sector, io.off, io.count), 0),
            .write => |io| _ = usys.replyTyped(shared.BlkResp, chan_h, transfer(.write, io.sector, io.off, io.count), 0),
            .flush => _ = usys.replyTyped(shared.BlkResp, chan_h, .ok, 0),
        }
    }
}

const Op = enum { read, write };

/// One request, done at once: there is no device to wait for. Bounded
/// by the client's ACTUAL mapped window and by the disk.
fn transfer(op: Op, sector: u64, off: u64, count: u64) shared.BlkResp {
    if (shm_va == 0) return .{ .io_err = .{ .code = 1 } };
    if (count < 1 or count > shared.blk_max_sectors or off % 512 != 0 or off + count * 512 > shm_len)
        return .{ .io_err = .{ .code = 3 } };
    if (sector >= sectors or count > sectors - sector) return .{ .io_err = .{ .code = 4 } };
    const window: [*]u8 = @ptrFromInt(shm_va + off);
    const at = disk[sector * 512 ..][0 .. count * 512];
    switch (op) {
        .read => @memcpy(window[0..at.len], at),
        .write => @memcpy(at, window[0..at.len]),
    }
    return .ok;
}

/// The async transport: every submitted entry is completed in order,
/// then one doorbell for the batch.
fn serveRing() void {
    const rb = ring orelse return;
    var completed = false;
    var e: shared.RingEntry = undefined;
    while (rb.sqPop(&e)) {
        const req = shared.decodeMsg(shared.BlkReq, e.words) orelse continue;
        const resp: shared.BlkResp = switch (req) {
            .read => |io| transfer(.read, io.sector, io.off, io.count),
            .write => |io| transfer(.write, io.sector, io.off, io.count),
            else => continue,
        };
        _ = rb.cqPush(.{ .id = e.id, .words = shared.encodeMsg(shared.BlkResp, resp) });
        completed = true;
    }
    if (completed and cq_bell != 0) _ = usys.notifySignal(cq_bell, 1);
}
