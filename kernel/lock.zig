//! Spinlocks. The IRQ-saving form is the default in kernel paths: a lock
//! taken with interrupts enabled invites deadlock the moment an interrupt
//! handler wants the same lock on the same core.

const std = @import("std");
const arch = @import("arch.zig");

/// What a core is doing with locks, for the report on a core that has
/// stopped: the lock it is waiting for and where it asked, and the
/// lock it took last and where. With the core a lock says holds it,
/// that is the chain of who waits for whom. A stalled core has
/// interrupts masked and cannot be asked; before this the report named
/// the thread it was running and nothing of where it stood.
pub const Seen = struct { lock: usize = 0, from: usize = 0 };
pub const max_cores = 8;
pub var waiting: [max_cores]Seen = @splat(.{});
pub var taken: [max_cores]Seen = @splat(.{});
/// Set once every core is up: before that a core may not know which
/// it is, and nothing is contended.
pub var watched: bool = false;

fn me() ?u32 {
    if (!@atomicLoad(bool, &watched, .monotonic)) return null;
    const c = arch.cpu.id();
    return if (c < max_cores) c else null;
}

pub const SpinLock = struct {
    /// 0 when free; else one more than the core that holds it (1 for
    /// a holder that did not know its core).
    v: std.atomic.Value(u32) = .init(0),

    pub fn lock(self: *SpinLock) void {
        self.lockFrom(@returnAddress());
    }

    fn lockFrom(self: *SpinLock, from: usize) void {
        const c = me();
        const mine: u32 = if (c) |x| x + 1 else 1;
        if (self.v.cmpxchgStrong(0, mine, .acquire, .monotonic) != null) {
            if (c) |x| waiting[x] = .{ .lock = @intFromPtr(self), .from = from };
            while (true) {
                if (self.v.cmpxchgWeak(0, mine, .acquire, .monotonic) == null) break;
                while (self.v.load(.monotonic) != 0) {
                    std.atomic.spinLoopHint();
                }
            }
            if (c) |x| waiting[x] = .{};
        }
        if (c) |x| taken[x] = .{ .lock = @intFromPtr(self), .from = from };
    }

    /// The core that holds it, if it is held by one that said.
    pub fn holder(self: *const SpinLock) ?u32 {
        const v = self.v.load(.monotonic);
        return if (v == 0) null else v - 1;
    }

    pub fn unlock(self: *SpinLock) void {
        self.v.store(0, .release);
    }

    /// Take the lock if it is free, without waiting: for a path whose
    /// lock order runs the other way (the idle core's steal holds a run
    /// queue and wants a thread; wake holds the thread and wants the
    /// queue) — the one that would wait gives up instead.
    pub fn tryLock(self: *SpinLock) bool {
        const c = me();
        const mine: u32 = if (c) |x| x + 1 else 1;
        if (self.v.cmpxchgStrong(0, mine, .acquire, .monotonic) != null) return false;
        if (c) |x| taken[x] = .{ .lock = @intFromPtr(self), .from = @returnAddress() };
        return true;
    }

    /// Mask IRQs on this core, then take the lock. Returns the saved
    /// interrupt state for unlockRestore.
    pub fn lockIrqSave(self: *SpinLock) arch.cpu.IrqState {
        const saved = arch.cpu.irqSave();
        self.lockFrom(@returnAddress());
        return saved;
    }

    pub fn unlockRestore(self: *SpinLock, saved: arch.cpu.IrqState) void {
        self.unlock();
        arch.cpu.irqRestore(saved);
    }
};

/// Say, for every core, what it waits for and what it took last.
pub fn dump(comptime say: anytype) void {
    for (0..max_cores) |c| {
        const w = waiting[c];
        const t = taken[c];
        if (w.lock == 0 and t.lock == 0) continue;
        if (w.lock != 0) {
            const l: *const SpinLock = @ptrFromInt(w.lock);
            const h: i64 = if (l.holder()) |x| x else -1;
            say("lock: core {d} WAITS for 0x{x} (asked from 0x{x}), held by core {d}; it last took 0x{x} from 0x{x}", .{ c, w.lock, w.from, h, t.lock, t.from });
        } else {
            say("lock: core {d} waits for nothing; it last took 0x{x} from 0x{x}", .{ c, t.lock, t.from });
        }
    }
}
