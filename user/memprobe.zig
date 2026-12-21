//! The domain drill's committed-memory probe (`mem_commit` /
//! `mem_decommit`, DESIGN "Committed memory"). Its .bss holds an arena
//! it commits and decommits; the kernel's drill driver holds the other
//! end of its channel and checks the accounts, the promised frames and
//! pmem at every step while the probe waits in its call. The role (x2):
//!
//!   1 the round trips: give back, take again (zero, never the old
//!     bytes), refused arguments, kernel copies into memory given back,
//!     a refusal by an account and by the machine's frames with the
//!     domain carrying on, a second thread's kernel copies racing a
//!     thousand decommits, and a mix of states left for teardown.
//!   2 touch memory given back, unsupervised: the domain dies.
//!   3 the same, supervised: the fault reaches the supervisor.
//!   4 a second thread storing into a page while the first gives it
//!     back: the store lands in the old page or faults, cleanly.
//!   5 touch the reserve (memory the image declares it does not commit
//!     at spawn) without committing it: the domain dies.
//!
//! The image declares a reserve (`reserve`, `usys.reserved`), so spawn
//! commits and promises the rest of its .bss and leaves the reserve not
//! committed: role 1 checks the charge at spawn is exactly that, and
//! commits part of the reserve (charged exactly) before it ends.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");

comptime {
    asm (usys.imageHeader("memprobe"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

const page = 4096;
const arena_pages = 256;
/// In .bss past what the image loads: the lazy range the calls act on.
var arena: [arena_pages * page]u8 align(page) = @splat(0);
var t_stack: [16 * 1024]u8 align(16) = @splat(0);
/// Reserved: not committed at spawn (the image header's commit_size ends
/// before it).
const reserve_pages = 64;
var reserve: [reserve_pages * page]u8 align(page) linksection(usys.reserved) = undefined;

var chan: u64 = 0;
var log_h: u64 = 0;

fn pages(first: usize, n: usize) []align(page) u8 {
    return @alignCast(arena[first * page ..][0 .. n * page]);
}

/// One step: the driver checks what it must while this call waits.
fn step(n: u64, a: u64, b: u64, c: u64) [4]u64 {
    const r = usys.callRaw(chan, .{ n, a, b, c }, 0);
    if (r.err != .ok) usys.exit(200 + n);
    return r.data;
}

export fn umain(log_handle: u64, chan_h: u64, role: u64) callconv(.c) noreturn {
    log_h = log_handle;
    chan = chan_h;
    switch (role) {
        1 => roundTrips(),
        2, 3 => touchGivenBack(),
        4 => racingStore(),
        5 => touchReserve(),
        else => usys.exit(250),
    }
}

fn errs(a: shared.Errno, b: shared.Errno, c: shared.Errno) u64 {
    return @intFromEnum(a) | @intFromEnum(b) << 8 | @intFromEnum(c) << 16;
}

fn roundTrips() noreturn {
    const reply = step(1, @intFromPtr(&arena), arena.len, @intFromPtr(&reserve));
    const introspect_h = reply[0];
    for (0..16) |p| @memset(pages(p, 1), @truncate(0x5a + p));
    _ = step(2, 0, 0, 0);

    // Give back 64 pages, 16 of them touched; again, nothing changes.
    const d1 = usys.memDecommit(pages(0, 64));
    const d2 = usys.memDecommit(pages(0, 64));
    _ = step(3, if (d1.err == .ok) d1.data[0] else 1000, if (d2.err == .ok) d2.data[0] else 1000, 0);

    // What is refused: not page-aligned, empty, outside the range (the
    // text, the stack), and a kernel copy into memory given back.
    const va = @intFromPtr(&arena);
    var on_stack: u64 = 0;
    const stack_page = @intFromPtr(&on_stack) & ~@as(u64, page - 1);
    const text_page = @intFromPtr(&umain) & ~@as(u64, page - 1);
    const e1 = usys.memDecommitAt(va + 1, page).err;
    const e2 = usys.memCommitAt(va, 0).err;
    const e3 = usys.memCommitAt(text_page, page).err;
    const e4 = usys.memDecommitAt(stack_page, page).err;
    const e5 = usys.sysStats(introspect_h, @as([*]u64, @ptrCast(@alignCast(&arena)))[0..64]).err;
    const e6 = usys.log(log_h, arena[0..16]);
    _ = step(4, errs(e1, e2, e3), errs(e4, e5, e6), 0);

    // Take 32 back: zero, not the pattern; a kernel copy goes through.
    const c1 = usys.memCommit(pages(0, 32));
    var zero: u64 = 1;
    for (arena[0 .. 32 * page]) |b| {
        if (b != 0) zero = 0;
    }
    const g = usys.sysStats(introspect_h, @as([*]u64, @ptrCast(@alignCast(&arena)))[0..64]).err;
    for (0..8) |p| @memset(pages(p, 1), 0x77);
    _ = step(5, if (c1.err == .ok) c1.data[0] else 1000, zero, @intFromEnum(g));

    // The rest of the 64: only the 32 not committed count.
    const c2 = usys.memCommit(pages(0, 64));
    _ = step(6, if (c2.err == .ok) c2.data[0] else 1000, 0, 0);

    // All 64 back: 32 touched (read), 32 promised and untouched.
    const d3 = usys.memDecommit(pages(0, 64));
    _ = step(7, if (d3.err == .ok) d3.data[0] else 1000, 0, 0);

    // The driver left the parent's account 24 pages of room.
    const r1 = usys.memCommit(pages(0, 64));
    const r2 = usys.memCommit(pages(0, 16));
    const r3 = usys.memCommit(pages(16, 16));
    const r4 = usys.memCommit(pages(16, 8));
    _ = step(8, errs(r1.err, r2.err, r3.err) | @as(u64, @intFromEnum(r4.err)) << 24, r1.data[0] | r3.data[0] << 8, r2.data[0] | r4.data[0] << 8);

    // The driver promised all but 8 of the machine's free frames.
    const r5 = usys.memCommit(pages(24, 40));
    _ = step(9, @intFromEnum(r5.err), r5.data[0], 0);
    const r6 = usys.memCommit(pages(24, 40));
    _ = step(10, if (r6.err == .ok) r6.data[0] else 1000, 0, 0);

    // A second thread copies through the kernel into page 100 and stores
    // into page 101 while this one gives page 100 back and takes it again.
    race_h = introspect_h;
    if (usys.threadCreate(&copier, 0, &t_stack) != .ok) usys.exit(240);
    while (@atomicLoad(u64, &race_ok, .acquire) + @atomicLoad(u64, &race_fault, .acquire) == 0) usys.yield();
    var bad_ops: u64 = 0;
    for (0..1000) |_| {
        if (usys.memDecommit(pages(100, 1)).err != .ok) bad_ops += 1;
        if (usys.memCommit(pages(100, 1)).err != .ok) bad_ops += 1;
    }
    @atomicStore(bool, &race_stop, true, .release);
    while (!@atomicLoad(bool, &race_done, .acquire)) usys.yield();
    _ = step(11, @atomicLoad(u64, &race_ok, .acquire), @atomicLoad(u64, &race_fault, .acquire), race_bad + bad_ops);

    // Leave every state for teardown: 4 promised pages touched, 10 given
    // back, the rest committed (untouched, promised or charged at spawn).
    for (0..4) |p| @memset(pages(p, 1), 0x33);
    const d4 = usys.memDecommit(pages(200, 10));
    _ = step(12, if (d4.err == .ok) d4.data[0] else 1000, 0, 0);

    // The reserve: 8 pages committed (charged exactly), written; 2 of
    // them touched, the rest left committed and untouched for teardown.
    const rc = usys.memCommit(@alignCast(reserve[0 .. 8 * page]));
    @memset(reserve[0 .. 2 * page], 0x44);
    _ = step(13, if (rc.err == .ok) rc.data[0] else 1000, reserve[page], 0);
    usys.exit(0);
}

var race_h: u64 = 0;
var race_stop: bool = false;
var race_done: bool = false;
var race_ok: u64 = 0;
var race_fault: u64 = 0;
var race_bad: u64 = 0;

fn copier(_: u64) callconv(.c) void {
    const target = @as([*]u64, @ptrCast(@alignCast(&arena[100 * page])))[0..64];
    const neighbour: *volatile u64 = @ptrCast(@alignCast(&arena[101 * page]));
    var i: u64 = 0;
    while (!@atomicLoad(bool, &race_stop, .acquire)) : (i += 1) {
        switch (usys.sysStats(race_h, target).err) {
            .ok => _ = @atomicRmw(u64, &race_ok, .Add, 1, .release),
            .fault => _ = @atomicRmw(u64, &race_fault, .Add, 1, .release),
            else => race_bad += 1,
        }
        neighbour.* = i;
        if (neighbour.* != i) race_bad += 1;
    }
    @atomicStore(bool, &race_done, true, .release);
}

/// Roles 2 and 3: page 5 given back, then read.
fn touchGivenBack() noreturn {
    @memset(pages(5, 1), 0x11);
    if (usys.memDecommit(pages(5, 1)).err != .ok) usys.exit(241);
    _ = step(1, @intFromPtr(&arena[5 * page]), 0, 0);
    const p: *volatile u8 = @ptrCast(&arena[5 * page]);
    _ = p.*;
    usys.exit(242); // reached only if the read did not fault
}

var stores: u64 = 0;

fn storer(_: u64) callconv(.c) void {
    const p: *volatile u64 = @ptrCast(@alignCast(&arena[7 * page]));
    var i: u64 = 0;
    while (true) : (i += 1) {
        p.* = i;
        @atomicStore(u64, &stores, i, .release);
    }
}

/// Role 5: the reserve's third page read, never committed.
fn touchReserve() noreturn {
    _ = step(1, @intFromPtr(&reserve[2 * page]), 0, 0);
    const p: *volatile u8 = @ptrCast(&reserve[2 * page]);
    _ = p.*;
    usys.exit(242); // reached only if the read did not fault
}

/// Role 4: page 7 given back under a second thread's stores.
fn racingStore() noreturn {
    _ = step(1, @intFromPtr(&arena[7 * page]), 0, 0);
    if (usys.threadCreate(&storer, 0, &t_stack) != .ok) usys.exit(240);
    while (@atomicLoad(u64, &stores, .acquire) < 1000) usys.yield();
    if (usys.memDecommit(pages(7, 1)).err != .ok) usys.exit(241);
    // The storer faults on its next store that misses the TLB; this
    // thread waits for the verdict.
    while (true) usys.sleepMs(1000);
}
