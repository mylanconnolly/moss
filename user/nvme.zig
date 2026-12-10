//! An NVMe drive: the block protocol over one namespace of one
//! controller, the one owner of both. For the Raspberry Pi 5's M.2 HAT
//! and any PC's drive; drilled on QEMU's `nvme` device.
//!
//! What it does, in order: stops the controller, gives it an admin
//! queue pair, starts it, asks what namespace 1 is (its size, and that
//! its blocks are 512 bytes), and makes one I/O queue pair. A read or
//! write is then one command naming up to 64 blocks.
//!
//! The controller reads and writes memory itself (DMA): the queues and
//! every block of data. All of it is this program's own DMA memory,
//! allocated once at start: four queue pages, one for a list of data
//! pages, one for the controller's answers about itself, and eight of
//! data. A client's blocks are copied between its buffer and those
//! eight pages, so the controller is never told an address that is not
//! this driver's. Where the machine has an IOMMU that is also all the
//! controller can reach.
//!
//! Kept simple on purpose, and the first things to change for speed:
//!   - One command at a time, each waited for by polling the completion
//!     queue. The controller's interrupt is not used.
//!   - One copy per block moved, through the eight data pages.
//!
//! Not done: namespaces other than 1; block sizes other than 512 (a
//! drive formatted with 4096-byte blocks is refused with a log line);
//! telling the drive which blocks are free (trim); its power states;
//! its temperature (to be a sensor).
//!
//! From the NVM Express Base Specification 1.4: the register map (3.1),
//! queue setup (7.6.1), and the Identify, Create I/O Queue, Read, Write
//! and Flush commands.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const blkserve = @import("blkserve.zig");

comptime {
    asm (usys.imageHeader("nvme"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

// Controller registers.
const r_cap = 0x00; // u64
const r_cc = 0x14;
const r_csts = 0x1c;
const r_aqa = 0x24;
const r_asq = 0x28; // u64
const r_acq = 0x30; // u64
const r_doorbells = 0x1000;

const cc_enable: u32 = 1;
/// Submission entries of 64 bytes (2^6), completion entries of 16 (2^4).
const cc_entry_sizes: u32 = (6 << 16) | (4 << 20);
const csts_ready: u32 = 1;
const csts_fatal: u32 = 2;

/// Entries in every queue. One command is ever outstanding; a queue
/// must hold at least two.
const q_len = 16;

const Sqe = extern struct {
    opcode: u8,
    flags: u8 = 0,
    cid: u16 = 0,
    nsid: u32 = 0,
    rsvd: [2]u64 = .{ 0, 0 },
    prp1: u64 = 0,
    prp2: u64 = 0,
    cdw10: u32 = 0,
    cdw11: u32 = 0,
    cdw12: u32 = 0,
    cdw13: u32 = 0,
    cdw14: u32 = 0,
    cdw15: u32 = 0,
};

const Cqe = extern struct {
    result: u32,
    rsvd: u32,
    sq_head: u16,
    sq_id: u16,
    cid: u16,
    /// Bit 0 is the phase; the rest is the status (0 = done).
    status: u16,
};

comptime {
    std.debug.assert(@sizeOf(Sqe) == 64 and @sizeOf(Cqe) == 16);
}

const Queue = struct {
    id: u16,
    sq: [*]volatile Sqe,
    cq: [*]volatile Cqe,
    tail: u16 = 0,
    head: u16 = 0,
    phase: u16 = 1,
};

const data_pages = 8; // 32 KB: one request of 64 blocks

var base: u64 = 0;
var log_h: u64 = 0;
var hz: u64 = 0;
var stride: u6 = 0;
var admin: Queue = undefined;
var io: Queue = undefined;
/// The data pages, the page listing them, and the page for Identify:
/// where this program sees them, and where the controller does.
var data_va: u64 = 0;
var data_dev: u64 = 0;
var list_dev: u64 = 0;
var ident_va: u64 = 0;
var ident_dev: u64 = 0;
var sectors: u64 = 0;
var next_cid: u16 = 1;
/// The last failed command's status.
var last_status: u16 = 0;
/// The first word of the last command's answer (what Get Features
/// answers with).
var last_result: u32 = 0;

/// Where the time goes, a thousand commands at a time: how many of
/// each kind, how much they moved, how long the drive took to answer
/// (`waited`, from the doorbell to the completion) and how long the
/// whole request took here (the copies and cache work as well). On
/// the Pi a download wrote at 14 MB/s through a link that does 100
/// (2026-12-03) and nothing said whether the drive, this driver or
/// the filesystem above was the slow one.
const Tally = struct {
    writes: u32 = 0,
    reads: u32 = 0,
    flushes: u32 = 0,
    write_kb: u64 = 0,
    read_kb: u64 = 0,
    write_waited: u64 = 0,
    read_waited: u64 = 0,
    flush_waited: u64 = 0,
    whole: u64 = 0,
    began: u64 = 0,
};
var tally: Tally = .{};
var waited: u64 = 0;
const tally_every = 1024;

fn toMs(cycles: u64) u64 {
    return cycles * 1000 / @max(hz, 1);
}

fn tallied(op: blkserve.Io, began: u64) void {
    const now = usys.cycles();
    if (tally.began == 0) tally.began = began;
    tally.whole +%= now -% began;
    switch (op.op) {
        .write => {
            tally.writes += 1;
            tally.write_kb += op.count / 2;
            tally.write_waited +%= waited;
        },
        .read => {
            tally.reads += 1;
            tally.read_kb += op.count / 2;
            tally.read_waited +%= waited;
        },
        .flush => {
            tally.flushes += 1;
            tally.flush_waited +%= waited;
        },
    }
    if (tally.writes + tally.reads + tally.flushes < tally_every) return;
    say("nvme: {d} commands over {d} ms, {d} ms of it here", .{ tally_every, toMs(now -% tally.began), toMs(tally.whole) });
    say("nvme:   {d} writes, {d} KB, the drive took {d} ms", .{ tally.writes, tally.write_kb, toMs(tally.write_waited) });
    say("nvme:   {d} reads, {d} KB, the drive took {d} ms", .{ tally.reads, tally.read_kb, toMs(tally.read_waited) });
    say("nvme:   {d} flushes, the drive took {d} ms", .{ tally.flushes, toMs(tally.flush_waited) });
    tally = .{};
}

fn r32(off: u64) *volatile u32 {
    return @ptrFromInt(base + off);
}
fn r64(off: u64) *align(4) volatile u64 {
    return @ptrFromInt(base + off);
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

/// The doorbell register for a queue's submission tail or completion
/// head.
fn doorbell(qid: u16, completion: bool) *volatile u32 {
    const n: u64 = 2 * @as(u64, qid) + @intFromBool(completion);
    return r32(r_doorbells + n * (@as(u64, 4) << stride));
}

fn waitReady(want: bool, ms: u64) bool {
    const end = usys.cycles() +% ms * hz / 1000;
    while (true) {
        const st = r32(r_csts).*;
        if (st & csts_fatal != 0) return false;
        if ((st & csts_ready != 0) == want) return true;
        if (@as(i64, @bitCast(end -% usys.cycles())) <= 0) return false;
        usys.yield();
    }
}

/// Submit one command on `q` and wait for its answer. False on any
/// status but success, or no answer in `ms`; `last_status` says which
/// (0xffff: no answer).
/// Write these bytes out to memory and drop them from the CPU's cache.
/// A drive on a board whose devices are not cache-coherent (the Pi 5)
/// reads and writes memory behind the cache: this is done after writing
/// anything the controller will read, and before reading anything it
/// has written (those lines are clean, and are only dropped). Nothing
/// here shares a cache line between the two: a submission entry is one
/// whole line and only this program writes it, a completion entry only
/// the controller. Found on the board, 2026-12-02: without it the first
/// command was never seen to complete.
fn flush(va: u64, len: u64) void {
    if (@import("builtin").cpu.arch != .aarch64) return;
    var a = va & ~@as(u64, 63);
    while (a < va + len) : (a += 64) {
        asm volatile ("dc civac, %[a]"
            :
            : [a] "r" (a),
        );
    }
    asm volatile ("dsb ish");
}

fn run(q: *Queue, cmd: Sqe, ms: u64) bool {
    const timed = usys.debugOn();
    const began = if (timed) usys.cycles() else 0;
    defer if (timed) {
        waited = usys.cycles() -% began;
    };
    var c = cmd;
    c.cid = next_cid;
    next_cid +%= 1;
    q.sq[q.tail] = c;
    flush(@intFromPtr(&q.sq[q.tail]), @sizeOf(Sqe));
    q.tail = (q.tail + 1) % q_len;
    usys.barrier();
    doorbell(q.id, false).* = q.tail;

    const end = usys.cycles() +% ms * hz / 1000;
    var spins: u32 = 0;
    while (true) {
        // The phase bit is the last thing the controller writes of an
        // entry. It is looked at alone, and the rest read only once it
        // has turned: an entry copied whole while it is being written
        // can pair the new phase with the old command's id (seen under
        // QEMU with KVM, 2026-12-02: a good write reported failed).
        flush(@intFromPtr(&q.cq[q.head]), @sizeOf(Cqe));
        const status_now = @as(*volatile u16, @ptrCast(&q.cq[q.head].status)).*;
        if (status_now & 1 == q.phase) {
            usys.barrier();
            const e = q.cq[q.head];
            q.head += 1;
            if (q.head == q_len) {
                q.head = 0;
                q.phase ^= 1;
            }
            doorbell(q.id, true).* = q.head;
            last_status = e.status >> 1;
            last_result = e.result;
            return e.cid == c.cid and last_status == 0;
        }
        if (@as(i64, @bitCast(end -% usys.cycles())) <= 0) {
            last_status = 0xffff;
            return false;
        }
        spins += 1;
        if (spins % 4096 == 0) usys.yield();
    }
}

fn bringUp() bool {
    const cap = r64(r_cap).*;
    stride = @intCast((cap >> 32) & 0xf);
    const max_entries = (cap & 0xffff) + 1;
    // The controller's own time limit for a change of its enable bit,
    // in units of 500 ms.
    const timeout_ms = @max(((cap >> 24) & 0xff) * 500, 1000);
    say("nvme: as found: capabilities {x:0>16}, configuration {x:0>8}, status {x:0>8}", .{ cap, r32(r_cc).*, r32(r_csts).* });
    if (max_entries < q_len) return failed("the controller's queues are shorter than this driver's");
    // Memory pages of 4096 bytes: the smallest the controller takes
    // must not be larger.
    if ((cap >> 48) & 0xf != 0) return failed("the controller wants memory pages larger than 4096 bytes");

    // Four queue pages, the data-page list, the Identify page; then the
    // data. Contiguous as the controller sees them. Zeroed here: an
    // unused completion entry must not look like an answer.
    const meta = usys.dmaAlloc(6);
    const data = usys.dmaAlloc(data_pages);
    if (meta.err != .ok or data.err != .ok) return failed("no DMA memory");
    const mva = meta.data[0];
    @memset(@as([*]u8, @ptrFromInt(mva))[0 .. 6 * 4096], 0);
    const mdev = meta.data[1];
    admin = .{ .id = 0, .sq = @ptrFromInt(mva), .cq = @ptrFromInt(mva + 4096) };
    io = .{ .id = 1, .sq = @ptrFromInt(mva + 2 * 4096), .cq = @ptrFromInt(mva + 3 * 4096) };
    const list: [*]volatile u64 = @ptrFromInt(mva + 4 * 4096);
    list_dev = mdev + 4 * 4096;
    ident_va = mva + 5 * 4096;
    ident_dev = mdev + 5 * 4096;
    data_va = data.data[0];
    data_dev = data.data[1];
    // Every data page after the first, for a command that spans more
    // than two.
    for (1..data_pages) |i| list[i - 1] = data_dev + i * 4096;
    flush(mva, 6 * 4096);

    // Stopped, given its admin queues, started.
    r32(r_cc).* = r32(r_cc).* & ~cc_enable;
    if (!waitReady(false, timeout_ms)) return failed("the controller did not stop");
    r32(r_aqa).* = ((q_len - 1) << 16) | (q_len - 1);
    r64(r_asq).* = mdev;
    r64(r_acq).* = mdev + 4096;
    r32(r_cc).* = cc_entry_sizes | cc_enable;
    if (!waitReady(true, timeout_ms)) return failed("the controller did not start");

    // Namespace 1: its size in blocks, and the block size of the format
    // in use.
    if (!run(&admin, .{ .opcode = 0x06, .nsid = 1, .prp1 = ident_dev, .cdw10 = 0 }, 2000)) return failed("Identify (namespace 1)");
    flush(ident_va, 4096);
    const ident: [*]const u8 = @ptrFromInt(ident_va);
    const blocks = std.mem.readInt(u64, ident[0..8], .little);
    const format = ident[26] & 0xf;
    const lbaf = std.mem.readInt(u32, ident[128 + @as(usize, format) * 4 ..][0..4], .little);
    const block_shift = (lbaf >> 16) & 0xff;
    if (blocks == 0) return failed("namespace 1 is empty or absent");
    if (block_shift != 9) {
        warn("nvme: the drive's blocks are {d} bytes; this system's are 512 and the drive is not read", .{@as(u64, 1) << @intCast(block_shift)});
        return false;
    }
    sectors = blocks;

    // One I/O queue pair: the completion queue first, then the
    // submission queue that reports to it. Neither raises an interrupt.
    const size: u32 = (q_len - 1) << 16;
    if (!run(&admin, .{ .opcode = 0x05, .prp1 = mdev + 3 * 4096, .cdw10 = size | 1, .cdw11 = 1 }, 2000)) return failed("Create I/O Completion Queue");
    if (!run(&admin, .{ .opcode = 0x01, .prp1 = mdev + 2 * 4096, .cdw10 = size | 1, .cdw11 = (1 << 16) | 1 }, 2000)) return failed("Create I/O Submission Queue");

    say("nvme: a drive of {f}, 512-byte blocks; one command at a time, polled, the controller's interrupt unused", .{shared.sizes.fmt(sectors * 512)});
    // Whether the drive answers a write before it is on the flash (its
    // volatile write cache; Get Features 6). Off, every write waits
    // for the flash. Only reported: the filesystem flushes where it
    // must either way.
    if (run(&admin, .{ .opcode = 0x0a, .cdw10 = 0x06 }, 2000)) {
        say("nvme: the drive's write cache is {s}", .{if (last_result & 1 != 0) "on" else "off"});
    } else say("nvme: the drive does not say whether it has a write cache (status {x:0>4})", .{last_status});
    if (usys.debugOn()) say("nvme: debug: where each {d} commands' time went will be said", .{tally_every});
    return true;
}

fn failed(what: []const u8) bool {
    warn("nvme: {s} failed (status {x:0>4}, controller status {x:0>8})", .{ what, last_status, r32(r_csts).* });
    return false;
}

/// One checked request from a client, carried out and counted.
fn transfer(req: blkserve.Io) shared.BlkResp {
    // The tally is for whoever is working on the drive's speed
    // (`debug=nvme` at boot); otherwise not even the clock is read.
    if (!usys.debugOn()) return carryOut(req);
    const began = usys.cycles();
    defer tallied(req, began);
    return carryOut(req);
}

fn carryOut(req: blkserve.Io) shared.BlkResp {
    if (req.op == .flush) {
        return if (run(&io, .{ .opcode = 0x00, .nsid = 1 }, 30_000)) .ok else blkserve.err(8);
    }
    const bytes = req.count * 512;
    const data: [*]u8 = @ptrFromInt(data_va);
    if (req.op == .write) {
        @memcpy(data[0..bytes], req.client.window(req.off)[0..bytes]);
        flush(data_va, bytes);
    }
    // One page: its address. Two: both addresses. More: the first and
    // the list of the rest.
    const prp2: u64 = if (bytes <= 4096) 0 else if (bytes <= 8192) data_dev + 4096 else list_dev;
    const ok = run(&io, .{
        .opcode = if (req.op == .read) 0x02 else 0x01,
        .nsid = 1,
        .prp1 = data_dev,
        .prp2 = prp2,
        .cdw10 = @truncate(req.sector),
        .cdw11 = @truncate(req.sector >> 32),
        .cdw12 = @intCast(req.count - 1),
    }, 30_000);
    if (!ok) {
        warn("nvme: a {s} of {d} blocks at {d} failed (status {x:0>4})", .{ @tagName(req.op), req.count, req.sector, last_status });
        return blkserve.err(8);
    }
    if (req.op == .read) {
        flush(data_va, bytes);
        @memcpy(req.client.window(req.off)[0..bytes], data[0..bytes]);
    }
    return .ok;
}

export fn umain(log: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    log_h = log;
    const setup = boot.take(chan_h);
    const dev_h = setup.device(.nvme);
    if (dev_h == 0) usys.exit(169);
    // Behind a link with a driver of its own (the Pi 5's external
    // PCIe link): nothing answers here until that link is up and the
    // drive found, and the drive cannot do DMA until the link's driver
    // lets it. On a PCI bus the machine's firmware set up, no such
    // give.
    const bus = setup.cap(.bus);
    if (bus != 0) {
        for ([_]shared.BusReq{ .ready, .master }) |ask| {
            switch (usys.callTyped(shared.BusReq, shared.BusResp, bus, ask, 0)) {
                .ok => |r| if (r != .up) {
                    warn("nvme: the link's driver says there is no drive to use (or it may not be a bus master)", .{});
                    usys.exit(171);
                },
                .err => usys.exit(171),
            }
        }
    }
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];
    hz = usys.cycleHz();
    if (!bringUp()) usys.exit(170);
    blkserve.init(sectors);

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            blkserve.bellRang();
            while (blkserve.nextRing()) |req| blkserve.complete(req.client, req.id, transfer(req));
            blkserve.ringBells();
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok and r.err != .client_dead) usys.exit(175);
        const req = blkserve.receive(chan_h, r) orelse continue;
        blkserve.reply(chan_h, transfer(req));
    }
}
