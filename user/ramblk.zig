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
const blkserve = @import("blkserve.zig");

comptime {
    asm (usys.imageHeader("ramblk"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

/// 48 MB: the program store, the assets tier and room for a home. It was
/// 32 MB, the size of the drills' disk images, until the named font
/// families joined the assets tier (9 MB, 2026-12-17): the store left
/// 11.6 MB, the tier no longer fitted, and the serial drill's first
/// write after it failed.
///
/// The disk is memory by declaration (the unit that names this image
/// chose it), so all of it is committed before the first block is
/// served: reserved (`usys.reserved`) and committed whole at start, the
/// frames promised, so no write can find the machine out of memory
/// later. A machine that cannot promise 48 MB refuses here, in a line
/// that says which account or the machine's frames, and the program
/// exits (176) with no disk served: nothing quietly stands in for it.
const disk_bytes = 48 << 20;
const sectors: u64 = disk_bytes / 512;
var disk: [disk_bytes]u8 align(4096) linksection(usys.reserved) = undefined;

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    _ = boot.take(chan_h);
    const held = usys.memCommitAt(@intFromPtr(&disk), disk_bytes);
    if (held.err != .ok) {
        _ = usys.warn(log_h, switch (held.data[0]) {
            1 => "ramblk: no disk: its account cannot hold 48 MB (the unit's budget is the bound)",
            2 => "ramblk: no disk: the machine cannot promise 48 MB of frames",
            else => "ramblk: no disk: no room for its page tables",
        });
        usys.exit(176);
    }
    blkserve.init(sectors);
    _ = usys.log(log_h, "ramblk: a 48 MB disk in memory, serving both transports; nothing on it survives a reboot");

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            blkserve.bellRang();
            // Every submitted entry is completed in order, then one
            // doorbell for each client's batch.
            while (blkserve.nextRing()) |io| {
                transfer(io);
                blkserve.complete(io.client, io.id, .ok);
            }
            blkserve.ringBells();
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok and r.err != .client_dead) usys.exit(175);
        const io = blkserve.receive(chan_h, r) orelse continue;
        transfer(io);
        blkserve.reply(chan_h, .ok);
    }
}

/// One request, done at once: there is no device to wait for. Checked
/// against its client's buffer and run before it reaches here.
fn transfer(io: blkserve.Io) void {
    const at = disk[io.sector * 512 ..][0 .. io.count * 512];
    switch (io.op) {
        .read => @memcpy(io.client.window(io.off)[0..at.len], at),
        .write => @memcpy(at, io.client.window(io.off)[0..at.len]),
        .flush => {},
    }
}
