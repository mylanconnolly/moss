//! Kernel threads and the per-core scheduler.
//!
//! Structurally SMP-honest: every core owns a run queue and an idle thread,
//! reachable through TPIDR_EL1, and nothing assumes a single core; the
//! locking is fine-grained (below).
//!
//! Preemption: the timer tick and every enqueue set `need_resched`; the
//! trap handler calls `preemptIfNeeded` after EOI (and the syscall return
//! path does). Context switches happen inside the IRQ handler on
//! the interrupted thread's kernel stack, so its trap frame simply waits on
//! that stack until the thread is next scheduled and the handler unwinds.
//!
//! Threads may carry a user address space (TTBR0 root + ASID): switching to
//! such a thread programs TTBR0 and enables its walks; switching to a pure
//! kernel thread disables TTBR0 walks entirely (TCR.EPD0) so no stale user
//! mappings are ever reachable from kernel-only contexts.
//!
//! Locking (no big lock): every core's run queue has its own lock, every
//! thread its own, sleepers theirs, and IPC objects theirs. A thread's
//! state is protected by the run-queue lock of the core it is queued on
//! or running on, and by its own lock while it is blocked or sleeping;
//! anyone else who wants to change it takes the thread lock first to
//! discover which. Order, outer to inner: IPC object → thread → run
//! queue → sleepers; the thread table lock is a leaf for slot alloc and
//! free. A blocking thread releases the object lock only after it holds
//! its run-queue lock, so a waker can never slip between "not yet in the
//! wait list" and "switched away"; a thread still switching away carries
//! `switching`, and whoever dequeues or frees it waits for that to clear.
//! schedule() is entered with the local run-queue lock held and IRQs
//! masked and always returns with the lock released — directly, or via
//! finishSwitch() at the resume point (schedule's return or the
//! new-thread trampoline), which also reaps an exited predecessor. No
//! logging while holding any of these.

const std = @import("std");
const arch = @import("arch.zig");
const timer = @import("timer.zig");
const ipc = @import("ipc.zig");
const cap = @import("cap.zig");
const kalloc = @import("kalloc.zig");
const lock = @import("lock.zig");
const log = @import("log.zig");
const mem = @import("mem.zig");
const pmem = @import("pmem.zig");
const tables = @import("tables.zig");

pub const max_cpus = 8;
/// The thread table's floor (see tables.zig): what a small machine has.
const floor_threads = 256;
/// How many threads one pass of the tick takes off a list into its
/// hand. The table may be thousands long on a large machine; the
/// tick's stack is not.
const tick_batch = 128;
/// Kernel stacks (kernel threads and every user thread's syscall stack):
/// 32K. Debug builds spend freely — a formatted log line is over a
/// kilobyte of frames — and an overflow lands in a neighbour's stack.
pub const stack_pages = 8;

pub const Error = error{
    NoThreadSlots,
    OutOfFrames,
    QuotaExceeded,
};

/// The port's saved-register layout and vector state (arch.thread): the
/// vector unit is per-thread state saved eagerly at every switch of a
/// user thread and never touched for kernel threads.
const Context = arch.thread.Context;
pub const FpState = arch.thread.FpState;

pub const State = enum {
    unused,
    ready,
    running,
    sleeping,
    /// Parked on an IPC object (channel queue, single waiter slot, ...).
    /// Exactly one of block_list/block_slot says where, so teardown can
    /// always unlink.
    blocked,
    exited,
};

pub const Thread = struct {
    ctx: Context = .{},
    fp: FpState = .{},
    id: u32 = 0,
    name: []const u8 = "",
    state: State = .unused,
    /// Pinned core, or null to balance round-robin on every enqueue —
    /// which also makes unpinned threads migrate, exercising SMP paths.
    affinity: ?u32 = null,
    /// A domain partition: the cores this thread may be placed on (0 =
    /// any core not reserved by another domain).
    cpu_mask: u64 = 0,
    /// Cycle count when this thread was last dispatched, for charging.
    run_start: u64 = 0,
    /// Parked on a core's throttled list (its domain is over budget) or
    /// its evict list (it may no longer be placed on that core).
    park: Park = .none,
    stack_pa: u64 = 0,
    stack_account: *kalloc.Account = &kalloc.kernel_account,
    /// Timer ticks this thread was current for — a debug count the dump
    /// shows; the real CPU budgets are the domain's (`cpu_charge`).
    cpu_ticks: u64 = 0,
    wake_tick: u64 = 0,
    /// User address space, or 0 for kernel-only threads.
    user_root: u64 = 0,
    asid: u16 = 0,
    /// Owning domain (opaque here to avoid an import cycle).
    user_ctx: ?*anyopaque = null,
    /// The domain's capability table (same for all its threads); lets IPC
    /// translate caps without reaching into domain internals.
    captable: ?*cap.Table = null,
    /// Where the thread currently is; exactly one is non-null unless the
    /// thread is sleeping (then it sits in the sleepers list) or exited.
    on_cpu: ?u32 = null,
    /// The core it last ran on: where a wake looks first, since what
    /// it was working on is in that core's caches.
    last_cpu: u32 = 0,
    queued_on: ?u32 = null,
    /// IPC mailbox: message words, an optional cap in transit, and the
    /// status the blocked operation completed with.
    ipc_data: [4]u64 = @splat(0),
    /// A counter this thread holds up while inside a kernel operation
    /// that must not be torn down under it (vm.run's `runners`). A thread
    /// freed in place — killed while blocked, its kernel stack never
    /// unwound — releases it in freeThread, as it does the cap in transit.
    pin: ?*u32 = null,
    ipc_cap_type: u8 = 0,
    ipc_cap_obj: u64 = 0,
    ipc_cap_badge: u64 = 0,
    /// The badge of the channel_b cap the caller used (delivered to recv).
    ipc_badge: u64 = 0,
    ipc_status: u64 = 0,
    /// While .blocked: the queue or single-waiter slot holding this thread.
    block_list: ?*std.DoublyLinkedList = null,
    block_slot: ?*?*Thread = null,
    /// Blocked inside recv, interruptible by a bound notification.
    in_recv: bool = false,
    /// Inside a syscall (set by the trap handler around dispatch). A kill
    /// requested from another core waits for the syscall to finish: a
    /// thread switched out and reaped mid-syscall leaks whatever the
    /// syscall held between allocating and publishing it.
    in_syscall: bool = false,
    /// Teardown asked this running thread to die; it does so at the next
    /// safe point — syscall exit, an interrupt from user mode, block, or
    /// sleep — never in the middle of kernel work.
    kill_pending: bool = false,
    /// The notification bound to this thread (an *ipc.Notification; opaque
    /// to avoid an import cycle). recv checks its latched bits before
    /// blocking so a signal can never be lost between recvs.
    bound_notif: ?*anyopaque = null,
    /// The lock of the object this thread is blocked on (a channel's or a
    /// notification's): whoever wants to unlink it — teardown, a bound
    /// notification's interrupt — takes that first, then the thread.
    block_lock: ?*lock.SpinLock = null,
    /// Linked into the sleepers list (under sleepers_lock).
    in_sleepers: bool = false,
    /// Set by the core switching away from this thread until its
    /// registers are saved (cleared by finishSwitch on the other side).
    switching: std.atomic.Value(bool) = .init(false),
    lock: lock.SpinLock = .{},
    node: std.DoublyLinkedList.Node = .{},
};

pub const Park = enum(u8) { none, throttled, evicted };

pub const SpawnOpts = struct {
    affinity: ?u32 = null,
    cpu_mask: u64 = 0,
    user_root: u64 = 0,
    asid: u16 = 0,
    user_ctx: ?*anyopaque = null,
    captable: ?*cap.Table = null,
    stack_account: *kalloc.Account = &kalloc.kernel_account,
};

pub const PerCpu = struct {
    /// Cache-line aligned: each core hammers its own lock and queue, and a
    /// neighbour's line bouncing between cores would cost the scaling.
    id: u32 align(128),
    current: *Thread,
    idle: *Thread,
    queue: std.DoublyLinkedList = .{},
    /// Threads of domains over their CPU budget, parked until the period
    /// resets (under this core's lock, like the queue).
    throttled: std.DoublyLinkedList = .{},
    /// Threads that may no longer run on this core (a partition claimed
    /// it): re-placed elsewhere at this core's next tick.
    evict: std.DoublyLinkedList = .{},
    /// A partition: this core is reserved for one domain's threads
    /// (and the idle thread); nothing else is placed here.
    reserved_by: ?*anyopaque = null,
    /// The thread this core last switched away from; finishSwitch clears
    /// its `switching` (or reaps it) on the other side of the switch.
    prev: ?*Thread = null,
    need_resched: bool = false,
    online: bool = false,
    ticks: u64 = 0, // debug
    /// Cycles this core spent running anything but its idle thread, for
    /// the machine's per-core load (sysinfo's buffer form). Written only
    /// by this core; a reader elsewhere sees a slightly stale count.
    busy: u64 = 0,
    lock: lock.SpinLock = .{},
    /// The vCPU this core is running right now (a *vm.Vcpu), and the
    /// one it ran last (whose virtual timer may still fire here).
    vcpu: ?*anyopaque = null,
    last_vcpu: ?*anyopaque = null,
};

var cpus: [max_cpus]PerCpu = undefined;

/// A core's tick count, for the timer's cross-core watch; null while it
/// is offline.
pub fn coreTicks(c: u32) ?u64 {
    if (c >= max_cpus or !cpus[c].online) return null;
    return @atomicLoad(u64, &cpus[c].ticks, .monotonic);
}

/// The name of the thread a core is running (a stalled core, named).
pub fn coreCurrentName(c: u32) []const u8 {
    if (c >= max_cpus or !cpus[c].online) return "-";
    return cpus[c].current.name;
}
var threads_floor: [floor_threads]Thread = @splat(.{});
var threads: []Thread = &threads_floor;

/// Size the thread table for this machine. Before any thread exists.
pub fn sizeTables(scale: usize) usize {
    threads = tables.sized(Thread, &threads_floor, floor_threads * scale);
    return threads.len;
}
var threads_lock: lock.SpinLock = .{};
var sleepers: std.DoublyLinkedList = .{};
var sleepers_lock: lock.SpinLock = .{};
var next_thread_id: u32 = 1;
var balance_next: u32 = 0;
var global_ticks: u64 = 0;

/// Invoked when a thread owned by a user context has been fully reaped —
/// under this core's run-queue lock from `finishSwitch`, under no
/// scheduler lock from `destroyOne` and the tick; keep it lock-light.
pub var user_thread_reaped: ?*const fn (*anyopaque) void = null;

/// The per-core pointer lives in the port's per-core register
/// (arch.cpu.thisCpu).
pub fn thisCpu() *PerCpu {
    return @ptrFromInt(arch.cpu.thisCpu());
}

/// Register the calling core: its current execution context becomes the
/// core's idle thread. Called once per core before that core enables IRQs.
pub fn registerCpu(cpu_id: u32) void {
    const irqs = threads_lock.lockIrqSave();
    const idle = allocThreadSlotLocked() catch @panic("no thread slot for idle");
    idle.name = "idle";
    idle.state = .running;
    idle.affinity = cpu_id;
    idle.on_cpu = cpu_id;
    const cpu = &cpus[cpu_id];
    cpu.* = .{ .id = cpu_id, .current = idle, .idle = idle, .online = true };
    threads_lock.unlockRestore(irqs);
    arch.cpu.setThisCpu(@intFromPtr(cpu));
}

pub fn uptimeTicks() u64 {
    return globalTicks();
}

pub fn onlineCount() u32 {
    var n: u32 = 0;
    for (&cpus) |*cpu| {
        if (cpu.online) n += 1;
    }
    return n;
}

pub fn spawn(name: []const u8, entry: *const fn (u64) void, arg: u64, opts: SpawnOpts) Error!*Thread {
    const stack_pa = pmem.allocContiguous(stack_pages) orelse return Error.OutOfFrames;
    errdefer pmem.freeContiguous(stack_pa, stack_pages);
    try opts.stack_account.charge(stack_pages * mem.page_size);
    errdefer opts.stack_account.credit(stack_pages * mem.page_size);

    const irqs = threads_lock.lockIrqSave();
    const t = allocThreadSlotLocked() catch |e| {
        threads_lock.unlockRestore(irqs);
        return e;
    };
    t.name = name;
    t.affinity = opts.affinity;
    t.stack_pa = stack_pa;
    t.stack_account = opts.stack_account;
    t.user_root = opts.user_root;
    t.asid = opts.asid;
    t.user_ctx = opts.user_ctx;
    t.captable = opts.captable;
    // New threads begin in the trampoline, which unlocks the scheduler and
    // enables IRQs, then calls entry(arg) through a C-ABI shim.
    arch.thread.initContext(&t.ctx, mem.physToVirt(stack_pa) + stack_pages * mem.page_size, @intFromPtr(entry), arg);
    t.cpu_mask = opts.cpu_mask;
    threads_lock.unlock();
    t.lock.lock();
    enqueueLocked(t);
    t.lock.unlock();
    restoreIrqs(irqs);
    return t;
}

fn restoreIrqs(irqs: arch.cpu.IrqState) void {
    arch.cpu.irqRestore(irqs);
}

fn maskIrqs() arch.cpu.IrqState {
    return arch.cpu.irqSave();
}

/// Give up the CPU voluntarily; the thread re-enters its queue (possibly on
/// another core, if unpinned).
pub fn yield() void {
    const irqs = maskIrqs();
    thisCpu().lock.lock();
    scheduleLocked();
    restoreIrqs(irqs);
}

/// Sleep for at least `ticks` timer ticks.
pub fn sleep(ticks: u64) void {
    const irqs = maskIrqs();
    const cpu = thisCpu();
    const t = cpu.current;
    std.debug.assert(t != cpu.idle); // the idle thread never sleeps
    t.lock.lock();
    cpu.lock.lock();
    // Teardown race: destroyThreadsOf may have marked this (then-running)
    // thread exited from another core while it was entering this syscall.
    // Overwriting that with .sleeping would resurrect it into the sleepers
    // list and the domain would never drain. Die here instead.
    if (t.state == .exited or t.kill_pending) {
        t.state = .exited;
        t.lock.unlock();
        scheduleLocked(); // never returns: exited threads are reaped
        unreachable;
    }
    t.state = .sleeping;
    t.wake_tick = global_ticks + ticks;
    // Raised before anyone can find us asleep: a tick that wakes us onto
    // another core must wait for this core to save our registers.
    t.switching.store(true, .release);
    sleepers_lock.lock();
    sleepers.append(&t.node);
    t.in_sleepers = true;
    sleepers_lock.unlock();
    t.lock.unlock();
    scheduleLocked();
    restoreIrqs(irqs);
}

pub fn exit() noreturn {
    _ = maskIrqs(); // this context never resumes
    const cpu = thisCpu();
    cpu.lock.lock();
    cpu.current.in_syscall = false;
    cpu.current.state = .exited;
    scheduleLocked();
    unreachable;
}

/// Kill every thread belonging to `ctx` (domain teardown). Threads not
/// currently running are freed immediately (unlinked from run queues,
/// sleepers, or whatever IPC object they block on); running ones are marked
/// exited and their cores nudged, so they die at the next preemption and
/// are reaped (each reap invokes user_thread_reaped). Returns how many were
/// freed on the spot.
pub fn destroyThreadsOf(ctx: *anyopaque) u32 {
    const irqs = maskIrqs();
    defer restoreIrqs(irqs);
    var freed: u32 = 0;
    for (threads) |*t| {
        if (@atomicLoad(State, &t.state, .acquire) == .unused or t.user_ctx != ctx) continue;
        if (destroyOne(t, ctx)) freed += 1;
    }
    return freed;
}

/// Tear down one thread of a dying domain. Every step peeks without
/// locks, then takes the locks in order and re-verifies; a transition
/// caught mid-flight (a stale object lock, a thread between queue and
/// core) is simply retried. Returns true if the thread was freed here
/// (a running thread is only marked; its core reaps it).
fn destroyOne(t: *Thread, ctx: *anyopaque) bool {
    const self_cpu = thisCpu().id;
    while (true) {
        // Blocked threads are unlinked under the object's lock, which is
        // taken before the thread's; read the object first, verify after.
        const bl = @atomicLoad(?*lock.SpinLock, &t.block_lock, .acquire);
        if (bl) |l| l.lock();
        t.lock.lock();
        if (t.user_ctx != ctx or t.state == .exited or t.state == .unused) {
            t.lock.unlock();
            if (bl) |l| l.unlock();
            return false;
        }
        if (t.block_lock != bl) {
            t.lock.unlock();
            if (bl) |l| l.unlock();
            std.atomic.spinLoopHint();
            continue;
        }
        switch (t.state) {
            .blocked => {
                if (t.block_list) |l| l.remove(&t.node);
                if (t.block_slot) |sl| sl.* = null;
                t.block_list = null;
                t.block_slot = null;
                t.block_lock = null;
                t.lock.unlock();
                bl.?.unlock();
                waitSwitched(t);
                // A cap it sent that nobody received (parked in a caller
                // queue, or a reply nobody will collect): its ref dies here.
                if (t.ipc_cap_type != 0) {
                    ipc.releaseCap(@enumFromInt(t.ipc_cap_type), t.ipc_cap_obj, t.ipc_cap_badge);
                    t.ipc_cap_type = 0;
                    t.ipc_cap_obj = 0;
                }
                freeThread(t);
                return true;
            },
            .sleeping => {
                sleepers_lock.lock();
                const ours = t.in_sleepers;
                if (ours) {
                    sleepers.remove(&t.node);
                    t.in_sleepers = false;
                } else {
                    // The tick has it in hand: it will see exited and
                    // free it.
                    t.state = .exited;
                }
                sleepers_lock.unlock();
                t.lock.unlock();
                if (!ours) return false;
                waitSwitched(t);
                freeThread(t);
                return true;
            },
            .ready, .running => {
                // Its run queue's (or core's) lock serializes with that
                // core's pick and preempt.
                if (t.queued_on) |q| {
                    const rq = &cpus[q];
                    rq.lock.lock();
                    if (t.queued_on == q and t.in_syscall) {
                        // Preempted in the middle of a syscall: let it
                        // run to the syscall's end, where it dies.
                        t.kill_pending = true;
                        rq.need_resched = true;
                        rq.lock.unlock();
                        t.lock.unlock();
                        return false;
                    }
                    if (t.queued_on == q) {
                        switch (t.park) {
                            .none => rq.queue.remove(&t.node),
                            .throttled => rq.throttled.remove(&t.node),
                            .evicted => rq.evict.remove(&t.node),
                        }
                        t.park = .none;
                        t.queued_on = null;
                        t.state = .exited;
                        rq.lock.unlock();
                        t.lock.unlock();
                        waitSwitched(t);
                        freeThread(t);
                        return true;
                    }
                    rq.lock.unlock();
                } else if (t.on_cpu) |c| {
                    const rq = &cpus[c];
                    rq.lock.lock();
                    if (rq.current == t) {
                        // Running: it dies at its next safe point (the
                        // core is nudged so that comes soon), and its
                        // core reaps and counts it.
                        t.kill_pending = true;
                        rq.need_resched = true;
                        rq.lock.unlock();
                        t.lock.unlock();
                        if (c != self_cpu) arch.intc.kick(c);
                        return false;
                    }
                    rq.lock.unlock();
                }
                // Between a queue and a core: let it land, then retry.
                t.lock.unlock();
                std.atomic.spinLoopHint();
                continue;
            },
            // Read as running by the guard, then gone: the thread called
            // exit() on its own core in between (its state moves under
            // that core's run-queue lock, not this thread lock) and may
            // already be reaped and recycled. Its core reaps and counts
            // it; there is nothing left for us to free.
            .exited, .unused => {
                t.lock.unlock();
                if (bl) |l| l.unlock();
                return false;
            },
        }
    }
}

/// Park the current thread on a wait queue or single-waiter slot of the
/// object whose lock `obj` the caller holds (IRQs masked), plus an
/// optional outer lock `outer` the caller also holds (a bound
/// notification's, taken before the channel's: the latched-bits peek and
/// the park must be one atomic step against signal). Both are released
/// here, after the run-queue lock is held, and are NOT held on return.
/// Returns when someone wakes the thread; its mailbox then holds the
/// operation's outcome.
pub fn block(list: ?*std.DoublyLinkedList, slot: ?*?*Thread, obj: *lock.SpinLock, outer: ?*lock.SpinLock) void {
    const cpu = thisCpu();
    const t = cpu.current;
    std.debug.assert(t != cpu.idle);
    t.lock.lock();
    cpu.lock.lock();
    // Same teardown race as sleep(): a concurrent destroy may have marked
    // this thread exited; parking it would overwrite that and leak it into
    // an IPC wait structure. Die instead.
    if (t.state == .exited or t.kill_pending) {
        t.state = .exited;
        t.lock.unlock();
        obj.unlock();
        if (outer) |o| o.unlock();
        // Dying with a cap in the mailbox (a call's attachment nobody
        // received): its ref must go, and releasing it may take a
        // channel lock, which comes before the run-queue lock in the
        // order — so let go of everything first. IRQs are masked, so
        // this core cannot preempt us in between.
        cpu.lock.unlock();
        if (t.ipc_cap_type != 0) {
            ipc.releaseCap(@enumFromInt(t.ipc_cap_type), t.ipc_cap_obj, t.ipc_cap_badge);
            t.ipc_cap_type = 0;
            t.ipc_cap_obj = 0;
        }
        cpu.lock.lock();
        scheduleLocked(); // never returns
        unreachable;
    }
    t.state = .blocked;
    t.block_list = list;
    t.block_slot = slot;
    t.block_lock = obj;
    // Raised before the object lock is released: a waker on another core
    // may enqueue us the instant it sees us blocked, and whoever dequeues
    // us must not run us until this core has saved our registers.
    t.switching.store(true, .release);
    if (list) |l| l.append(&t.node);
    if (slot) |sl| sl.* = t;
    t.lock.unlock();
    // From here a waker can find us; it waits for `switching` to clear
    // before running us anywhere.
    obj.unlock();
    if (outer) |o| o.unlock();
    scheduleLocked();
    t.block_list = null;
    t.block_slot = null;
    t.block_lock = null;
}

/// Wake a blocked thread the caller has already unlinked (popped from its
/// queue / cleared from its slot), holding the object's lock.
pub fn wake(t: *Thread) void {
    wakeOn(t, false);
}

/// The same, by a thread that is handing over to the one it wakes: a
/// caller about to block for its server's reply, a server answering
/// the caller that is waiting for it. The woken thread goes onto this
/// core, behind the waker, and runs when the waker blocks or reaches
/// its next preemption point, with no other core woken for it.
pub fn wakeHere(t: *Thread) void {
    wakeOn(t, true);
}

fn wakeOn(t: *Thread, here: bool) void {
    t.lock.lock();
    std.debug.assert(t.state == .blocked);
    t.block_list = null;
    t.block_slot = null;
    t.block_lock = null;
    enqueueOn(t, here);
    t.lock.unlock();
}

/// A bound notification interrupting a thread blocked in recv: with the
/// notification's lock held, take the object it blocks on, then the
/// thread, and verify before unlinking. Returns false when the thread was
/// not (or no longer) blocked in recv — the latched bits will be seen at
/// its next recv.
pub fn interruptRecv(t: *Thread, status: u64) bool {
    if (!@atomicLoad(bool, &t.in_recv, .acquire)) return false;
    const bl = @atomicLoad(?*lock.SpinLock, &t.block_lock, .acquire) orelse return false;
    bl.lock();
    t.lock.lock();
    const ok = t.state == .blocked and t.in_recv and t.block_lock == bl and t.block_slot != null;
    if (ok) {
        t.block_slot.?.* = null;
        t.block_list = null;
        t.block_slot = null;
        t.block_lock = null;
        t.ipc_status = status;
        enqueueLocked(t);
    }
    t.lock.unlock();
    bl.unlock();
    return ok;
}

fn waitSwitched(t: *Thread) void {
    while (t.switching.load(.acquire)) std.atomic.spinLoopHint();
}

/// Whether `t` has finished switching away on whatever core last ran
/// it, given a moment: the other side of a switch is a few dozen
/// instructions, so a short spin is nearly always enough. False means
/// it is not safe to run `t` yet and the caller must not keep waiting
/// (see scheduleLocked).
fn switchedSoon(t: *Thread) bool {
    var spins: u32 = 0;
    while (t.switching.load(.acquire)) : (spins += 1) {
        if (spins == 2000) return false;
        std.atomic.spinLoopHint();
    }
    return true;
}
/// Times a core put a still-switching thread back and ran something
/// else (the debug dump shows it).
var deferred_switches: u64 = 0;

/// Timer-tick hook, called from IRQ context (IRQs masked) on every core.
/// Core 0 additionally advances global time and wakes due sleepers.
pub fn onTick(is_timekeeper: bool) void {
    const cpu = thisCpu();
    cpu.current.cpu_ticks += 1;
    cpu.ticks += 1;
    // Charge the running thread's domain up to now, so a long run shows
    // in its account before it is switched away.
    chargeRun(cpu.current, cycles());

    if (is_timekeeper) {
        global_ticks += 1;
        ipc.timerTick(global_ticks);
        arch.vm.tick();
        if (global_ticks % cpu_period_ticks == 0) periodReset();
        // Take the due sleepers off the list first (sleepers lock alone),
        // then wake each under its own lock — never both at once.
        // A hand's worth at a time, until a pass does not fill the hand.
        while (true) {
            var due: [tick_batch]*Thread = undefined;
            var n: usize = 0;
            sleepers_lock.lock();
            var it = sleepers.first;
            while (it) |node| {
                if (n == tick_batch) break;
                const next = node.next;
                const t: *Thread = @alignCast(@fieldParentPtr("node", node));
                if (t.wake_tick <= global_ticks) {
                    sleepers.remove(node);
                    t.in_sleepers = false;
                    due[n] = t;
                    n += 1;
                }
                it = next;
            }
            sleepers_lock.unlock();
            for (due[0..n]) |t| {
                t.lock.lock();
                if (t.state == .sleeping) {
                    enqueueLocked(t);
                    t.lock.unlock();
                } else {
                    // Torn down while in our hand (destroyOne saw it off the
                    // sleepers list and left it to us, uncounted): reap, not
                    // merely free — its domain is waiting for the count.
                    t.lock.unlock();
                    waitSwitched(t);
                    reap(t);
                }
            }
            if (n < tick_batch) break;
        }
    }

    // Evicted threads: off this core's lock first, then re-placed under
    // their own (thread → run queue, in order).
    // (A hand's worth: more than that stay on the list for the next tick.)
    var evicted: [tick_batch]*Thread = undefined;
    var ne: usize = 0;
    cpu.lock.lock();
    while (ne < tick_batch) {
        const node = cpu.evict.popFirst() orelse break;
        evicted[ne] = @alignCast(@fieldParentPtr("node", node));
        ne += 1;
    }
    // Round-robin: preempt whenever someone else is waiting for this core,
    // when the running domain has spent its budget, or when the running
    // thread no longer belongs here.
    const cur = cpu.current;
    if (cpu.queue.first != null or (cur != cpu.idle and (overBudget(cur) or (cur.affinity == null and !placeable(cur, cpu.id))))) cpu.need_resched = true;
    // A thread waiting here behind one that is running, while another
    // core has nothing to do: that core is asked to come and take it.
    // Handing over keeps a caller and its service on one core, which
    // is right while they take turns and wrong once one of them has
    // work of its own; this is what parts them, within a tick.
    const crowded = cpu.queue.first != null and cur != cpu.idle;
    cpu.lock.unlock();
    if (crowded) {
        var i: u32 = 1;
        while (i < max_cpus) : (i += 1) {
            const c = (cpu.id + i) % max_cpus;
            if (!idleNow(c) or cpus[c].reserved_by != null) continue;
            @atomicStore(bool, &cpus[c].need_resched, true, .release);
            arch.intc.kick(c);
            break;
        }
    }
    for (evicted[0..ne]) |t| {
        t.lock.lock();
        t.queued_on = null;
        enqueueLocked(t);
        t.lock.unlock();
    }
}

/// A new budget period: every domain's spent cycles go to zero, and
/// every parked thread goes back on its core's queue.
fn periodReset() void {
    if (cpu_period_reset) |f| f();
    for (&cpus, 0..) |*cpu, i| {
        if (!cpu.online) continue;
        const rq = &cpus[i];
        rq.lock.lock();
        var woke = false;
        while (rq.throttled.popFirst()) |node| {
            const t: *Thread = @alignCast(@fieldParentPtr("node", node));
            t.park = .none;
            rq.queue.append(node);
            woke = true;
        }
        if (woke) rq.need_resched = true;
        rq.lock.unlock();
        if (woke and rq != thisCpu()) arch.intc.kick(@intCast(i));
    }
}

/// The thread running on core `c` right now (a racy peek, for drills).
pub fn currentOn(c: u32) *Thread {
    return cpus[c].current;
}

pub fn isIdle(t: *Thread) bool {
    for (&cpus) |*cpu| {
        if (cpu.online and cpu.idle == t) return true;
    }
    return false;
}

/// Called by the trap handler after EOI when returning from an interrupt.
pub fn preemptIfNeeded() void {
    const cpu = thisCpu();
    const cur = cpu.current;
    if (cur.kill_pending and !cur.in_syscall) {
        // The safe point: at EL0 (an interrupt from user code) or on the
        // way back there (syscall exit). Die here; the next thread reaps.
        _ = maskIrqs();
        cpu.lock.lock();
        cur.state = .exited;
        scheduleLocked();
        unreachable;
    }
    if (!@atomicLoad(bool, &cpu.need_resched, .acquire)) return;
    const irqs = maskIrqs();
    cpu.lock.lock();
    cpu.need_resched = false;
    scheduleLocked();
    restoreIrqs(irqs);
}

pub fn globalTicks() u64 {
    return @atomicLoad(u64, &global_ticks, .monotonic);
}

pub fn currentName() []const u8 {
    return thisCpu().current.name;
}

/// Debug: log every live thread and where it is.
pub fn debugDump() void {
    for (threads) |*t| {
        if (t.state == .unused) continue;
        var nb: [16]u8 = undefined;
        const on: []const u8 = if (t.block_lock) |l| ipc.describeLock(l, &nb) else "-";
        log.info("thread {s}#{d}: {t} park={t} aff={?d} mask=0x{x} in_recv={} list={} slot={} on={s} w0=0x{x} badge={d} wake={d} cpu={?d} q={?d}", .{
            t.name,               t.id,
            t.state,              t.park,
            t.affinity,           t.cpu_mask,
            t.in_recv,            t.block_list != null,
            t.block_slot != null, on,
            t.ipc_data[0],        t.ipc_badge,
            t.wake_tick,          t.on_cpu,
            t.queued_on,
        });
    }
    for (&cpus) |*c| {
        if (!c.online) continue;
        var qlen: usize = 0;
        var it = c.queue.first;
        while (it) |node| : (it = node.next) qlen += 1;
        var elen: usize = 0;
        var eit = c.evict.first;
        while (eit) |node| : (eit = node.next) elen += 1;
        var tlen: usize = 0;
        var tit = c.throttled.first;
        while (tit) |node| : (tit = node.next) tlen += 1;
        log.info("cpu{d}: qlen={d} evict={d} throttled={d} need_resched={} current={s} ticks={d} stolen(all)={d}", .{
            c.id, qlen, elen, tlen, c.need_resched, c.current.name, c.ticks, stolen,
        });
    }
}

pub fn ticksOfCurrent() u64 {
    return thisCpu().current.cpu_ticks;
}

fn allocThreadSlotLocked() Error!*Thread {
    for (threads) |*t| {
        if (t.state == .unused) {
            resetThread(t);
            t.id = next_thread_id;
            t.state = .ready;
            next_thread_id += 1;
            return t;
        }
    }
    return Error.NoThreadSlots;
}
/// Every field to its default except the lock word — a peer (teardown's
/// peek, a bound notification's interrupt) may hold or be spinning on it,
/// and `t.* = .{ .lock = t.lock }` read and rewrote it unlocked — and
/// `state` last, as the one release store that publishes the slot free.
fn resetThread(t: *Thread) void {
    inline for (std.meta.fields(Thread)) |f| {
        if (comptime !std.mem.eql(u8, f.name, "lock") and !std.mem.eql(u8, f.name, "state")) @field(t, f.name) = f.defaultValue().?;
    }
    @atomicStore(State, &t.state, .unused, .release);
}

/// Put a thread (its lock held, on no queue) onto a run queue: its
/// pinned core, or the one where it will run soonest and warmest.
///
/// Placement was the next core in rotation, whatever was there, so
/// that threads would migrate and the SMP paths be exercised. It also
/// meant that a call to a service and the reply to it each crossed to
/// another core three times in four, with that core woken by an
/// interrupt to run a thread whose caller had been on this one; and,
/// since the rotation is one counter, that whether a program's calls
/// crossed or stayed was settled by how its wakes happened to fall
/// against everyone else's, for the whole run. The browser's drill,
/// a few hundred calls to the font service a frame, took 8 seconds
/// or 35 (2026-12-09).
///
/// Now: a thread woken by one that is handing over to it (`here`)
/// stays on this core. Any other goes to the core it last ran on if
/// that is idle, else to any idle core, else to its last core, and
/// only then round the rotation. An idle core is one running its idle
/// thread with nothing queued, read without its lock: a guess, which
/// a steal or the tick's balancing corrects.
fn enqueueLocked(t: *Thread) void {
    enqueueOn(t, false);
}

fn idleNow(c: u32) bool {
    const cpu = &cpus[c];
    return cpu.online and cpu.current == cpu.idle and cpu.queue.first == null;
}

fn enqueueOn(t: *Thread, here: bool) void {
    t.state = .ready;
    t.park = .none;
    const target = t.affinity orelse blk: {
        const me = thisCpu().id;
        if (here and placeable(t, me)) break :blk me;
        const last = t.last_cpu;
        if (placeable(t, last) and idleNow(last)) break :blk last;
        var i: u32 = 1;
        while (i < max_cpus) : (i += 1) {
            const c = (last + i) % max_cpus;
            if (placeable(t, c) and idleNow(c)) break :blk c;
        }
        if (placeable(t, last)) break :blk last;
        var tries: u32 = 0;
        while (tries < max_cpus) : (tries += 1) {
            const c = @atomicRmw(u32, &balance_next, .Add, 1, .monotonic) % max_cpus;
            if (placeable(t, c)) break :blk c;
        }
        break :blk 0;
    };
    const rq = &cpus[target];
    rq.lock.lock();
    t.queued_on = target;
    rq.queue.append(&t.node);
    // Kick the target so wakeups run in microseconds, not at the next
    // 100ms tick: another core gets an SGI (leaving wfi -> preempt path);
    // our own core is handled at the next preempt point (IRQ exit or
    // syscall return).
    rq.need_resched = true;
    rq.lock.unlock();
    if (rq != thisCpu()) arch.intc.kick(target);
}

/// May thread `t` be placed on core `c`: online, inside the thread's
/// partition mask if it has one, and not another domain's reserved core.
fn placeable(t: *Thread, c: u32) bool {
    const cpu = &cpus[c];
    if (!cpu.online) return false;
    if (t.cpu_mask != 0 and (t.cpu_mask >> @intCast(c)) & 1 == 0) return false;
    if (cpu.reserved_by) |who| {
        if (t.user_ctx != who) return false;
    }
    return true;
}

/// Reserve `mask`'s cores for domain `who`, exclusively: nothing else is
/// placed there from now on (threads already there drain at their next
/// switch). Core 0 (the timekeeper, the kernel's own threads) cannot be
/// reserved; a core already reserved cannot be reserved again.
/// Reservations are checked and taken under one lock: two spawns with
/// overlapping partitions on two cores cannot both succeed.
var reserve_lock: lock.SpinLock = .{};
pub fn reserveCores(mask: u64, who: *anyopaque) bool {
    const irqs = reserve_lock.lockIrqSave();
    defer reserve_lock.unlockRestore(irqs);
    var c: u32 = 0;
    while (c < max_cpus) : (c += 1) {
        if ((mask >> @intCast(c)) & 1 == 0) continue;
        if (c == 0 or !cpus[c].online or cpus[c].reserved_by != null) return false;
    }
    c = 0;
    while (c < max_cpus) : (c += 1) {
        if ((mask >> @intCast(c)) & 1 == 0) continue;
        cpus[c].reserved_by = who;
        // Whoever is there is told to go now, not at its next tick.
        @atomicStore(bool, &cpus[c].need_resched, true, .release);
        if (&cpus[c] != thisCpu()) arch.intc.kick(c);
    }
    return true;
}

/// Are `who`'s reserved cores its own yet: each running one of its
/// threads, or nothing? A spawn waits for this before it answers, so
/// that a domain told it has a core has it.
pub fn coresClear(who: *anyopaque) bool {
    for (&cpus) |*cpu| {
        if (cpu.reserved_by != who) continue;
        const cur = cpu.current;
        if (cur != cpu.idle and cur.user_ctx != who and cur.affinity == null) return false;
    }
    return true;
}

pub fn releaseCores(who: *anyopaque) void {
    const irqs = reserve_lock.lockIrqSave();
    defer reserve_lock.unlockRestore(irqs);
    for (&cpus) |*cpu| {
        if (cpu.reserved_by == who) cpu.reserved_by = null;
    }
}

/// CPU budgets (domain.zig registers these): charge a domain for cycles
/// its thread ran; ask whether it is over budget; reset every period.
pub var cpu_charge: ?*const fn (*anyopaque, u64) void = null;
pub var cpu_over_budget: ?*const fn (*anyopaque) bool = null;
pub var cpu_period_reset: ?*const fn () void = null;
pub const cpu_period_ticks: u64 = timer.ticks_per_second; // 1 s

fn cycles() u64 {
    return arch.cpu.cycles();
}

fn chargeRun(t: *Thread, now: u64) void {
    const cpu = thisCpu();
    if (t != cpu.idle) cpu.busy +%= now -% t.run_start;
    if (t.user_ctx) |d| {
        if (cpu_charge) |f| f(d, now -% t.run_start);
    }
    t.run_start = now;
}

/// A core's busy cycles so far (0 for one that is not online).
pub fn busyCycles(i: usize) u64 {
    if (i >= max_cpus or !cpus[i].online) return 0;
    return cpus[i].busy;
}

fn overBudget(t: *Thread) bool {
    const d = t.user_ctx orelse return false;
    const f = cpu_over_budget orelse return false;
    return f(d);
}

/// Core scheduling decision. Local run-queue lock held, IRQs masked;
/// returns with the lock released.
/// May the thread this core is running go on running here when nothing
/// else is waiting: it is still running, within its budget, and this
/// is a core it may be on. The last was not asked: a thread on a core
/// that had since been reserved for another domain left only when one
/// of the owner's threads arrived to push it out, so a reservation was
/// not exclusive until then (the CPU drill's one wrong sample in 350,
/// always the first: 'greedy' still on core 3).
fn mayStay(prev: *Thread, cpu: *PerCpu) bool {
    if (prev.state != .running) return false;
    if (prev == cpu.idle) return true;
    if (overBudget(prev)) return false;
    return prev.affinity != null or placeable(prev, cpu.id);
}

fn scheduleLocked() void {
    const cpu = thisCpu();
    const prev = cpu.current;
    const now = cycles();

    // The next runnable thread whose domain has budget left; the others
    // wait on the throttled list for the period to reset.
    const picked: ?*Thread = blk: {
        while (cpu.queue.popFirst()) |node| {
            const t: *Thread = @alignCast(@fieldParentPtr("node", node));
            if (t.affinity == null and !placeable(t, cpu.id)) {
                t.park = .evicted;
                cpu.evict.append(&t.node);
                continue;
            }
            if (overBudget(t)) {
                t.park = .throttled;
                cpu.throttled.append(&t.node);
                continue;
            }
            t.queued_on = null;
            break :blk t;
        }
        // Nothing of our own, and the running thread is leaving or over
        // budget: before idling, take a thread another core has waiting.
        // An idle core that was kicked looks too (the tick's
        // balancing kicks one when a thread waits behind another).
        if (prev == cpu.idle or !mayStay(prev, cpu)) {
            if (stealLocked(cpu)) |t| break :blk t;
        }
        break :blk null;
    };
    var next: *Thread = if (picked) |t| t else if (mayStay(prev, cpu)) {
        prev.switching.store(false, .release);
        cpu.lock.unlock();
        return; // nothing else to run, keep going
    } else cpu.idle;

    if (next == prev) {
        // Woken before we managed to leave: carry on.
        prev.state = .running;
        prev.switching.store(false, .release);
        cpu.lock.unlock();
        return;
    }
    // Woken while still switching away on another core: let that core
    // finish saving it before we run it here — but never wait for it
    // without bound. The other core may be standing exactly here,
    // waiting for OUR outgoing thread, which it was handed the same way:
    // two threads on two cores that block at once and are each woken
    // onto the other's queue (a call and its reply crossing). Each core
    // then holds its run-queue lock, interrupts masked, waiting for a
    // flag only the other can clear by finishing its own switch, and
    // every other core queues up behind the two locks. (2026-11-30: the
    // desktop drills' intermittent failures, three cores stalled, the
    // watchdog's dump naming this line on two of them.) So: a short
    // spin, which is all the common case needs, and then the thread
    // goes back to the head of the queue and this core runs something
    // whose context is certainly at rest — the thread it was running,
    // if that can go on, or its idle thread — and asks to be
    // rescheduled at once. Its own switch then completes, the other
    // core's wait ends, and the thread is picked up a moment later.
    if (!switchedSoon(next)) {
        next.queued_on = cpu.id;
        cpu.queue.prepend(&next.node);
        deferred_switches += 1;
        cpu.need_resched = true;
        arch.intc.kick(cpu.id);
        if (mayStay(prev, cpu)) {
            prev.switching.store(false, .release);
            cpu.lock.unlock();
            return;
        }
        next = cpu.idle;
        if (next == prev) {
            prev.state = .running;
            prev.switching.store(false, .release);
            cpu.lock.unlock();
            return;
        }
    }

    chargeRun(prev, now);
    next.run_start = now;
    switch (prev.state) {
        // Preempted: back onto the local queue (migration happens on
        // wakeups, where the target core's lock is taken in order) — or
        // parked, if its domain has spent its budget.
        .running => if (prev != cpu.idle) {
            prev.state = .ready;
            prev.queued_on = cpu.id;
            if (prev.affinity == null and !placeable(prev, cpu.id)) {
                prev.park = .evicted;
                cpu.evict.append(&prev.node);
            } else if (overBudget(prev)) {
                prev.park = .throttled;
                cpu.throttled.append(&prev.node);
            } else {
                cpu.queue.append(&prev.node);
            }
        },
        .exited, .sleeping, .blocked, .ready, .unused => {},
    }
    prev.switching.store(true, .release);
    prev.on_cpu = null;
    next.state = .running;
    next.on_cpu = cpu.id;
    next.last_cpu = cpu.id;
    cpu.current = next;
    cpu.prev = prev;
    arch.mmu.switchUser(next.user_root, next.asid);
    if (next.user_root != 0) arch.thread.setKernelStack(mem.physToVirt(next.stack_pa) + stack_pages * mem.page_size);
    // Vector state travels with user threads (see FpState). Exited
    // threads skip the save — their state is about to be reaped.
    if (prev.user_root != 0 and prev.state != .exited) arch.thread.fpSave(&prev.fp);
    if (next.user_root != 0) arch.thread.fpRestore(&next.fp);
    arch.thread.switchContext(&prev.ctx, &next.ctx);
    // We are back on this thread, possibly much later, holding the
    // run-queue lock of whichever core switched to us.
    finishSwitch();
}

/// An idle core pulls a ready thread off another core's queue (2026-10-08).
/// Placement is round-robin at wake and a running thread never moves,
/// so two spinners placed on one core shared it while a neighbour sat
/// idle (the CPU drill's greedy domain at 957‰ of a core, 1940‰ when
/// the dice fell the other way). Lock order: this core's queue is held
/// by the caller, the victim's and the thread's are tried, never waited
/// for — wake holds a thread and then takes a queue, two idle cores may
/// eye each other, and nothing here may wait on either. Only a thread
/// without affinity, placeable here and within budget is taken; the
/// victim keeps its throttled and evicted lists.
fn stealLocked(cpu: *PerCpu) ?*Thread {
    var i: u32 = 1;
    while (i < max_cpus) : (i += 1) {
        const c = (cpu.id + i) % max_cpus;
        const victim = &cpus[c];
        if (!victim.online or victim.queue.first == null) continue;
        if (!victim.lock.tryLock()) continue;
        defer victim.lock.unlock();
        var it = victim.queue.first;
        while (it) |node| : (it = node.next) {
            const t: *Thread = @alignCast(@fieldParentPtr("node", node));
            if (t.affinity != null or !placeable(t, cpu.id) or overBudget(t)) continue;
            if (!t.lock.tryLock()) continue;
            defer t.lock.unlock();
            // Re-read under the thread's lock: still ours to take?
            if (t.state != .ready or t.park != .none or t.queued_on != c) continue;
            victim.queue.remove(node);
            t.queued_on = null;
            stolen += 1;
            return t;
        }
    }
    return null;
}
/// Threads an idle core took from a loaded one (the debug dump shows it).
var stolen: u64 = 0;

/// The other side of a switch, on the new thread: the predecessor is now
/// fully off this core — reap it if it exited, else let others run it —
/// and the run-queue lock taken before the switch is released.
fn finishSwitch() void {
    const cpu = thisCpu();
    if (cpu.prev) |p| {
        cpu.prev = null;
        if (p.state == .exited) {
            reap(p);
        } else {
            p.switching.store(false, .release);
        }
    }
    cpu.lock.unlock();
}

/// Free a thread nobody can reach any more (off every queue and object,
/// registers saved). The slot is recycled under the table lock; the lock
/// word survives so a late unlock by a racing peek cannot clobber it.
fn freeThread(t: *Thread) void {
    if (t.pin) |p| {
        _ = @atomicRmw(u32, p, .Sub, 1, .acq_rel);
        t.pin = null;
    }
    pmem.freeContiguous(t.stack_pa, stack_pages);
    t.stack_account.credit(stack_pages * mem.page_size);
    threads_lock.lock();
    resetThread(t);
    threads_lock.unlock();
}

fn reap(dead: *Thread) void {
    const ctx = dead.user_ctx;
    freeThread(dead);
    if (ctx) |c| {
        if (user_thread_reaped) |cb| cb(c);
    }
}

/// First code run by a new thread, called from the trampoline with the
/// run-queue lock still held and IRQs masked.
export fn schedThreadStart() callconv(.c) void {
    finishSwitch();
    arch.cpu.irqEnable();
}

/// C-ABI shim between the trampoline and the entry function: the entry
/// pointer uses Zig's unspecified calling convention (hidden parameters in
/// Debug builds included), so the call must be emitted by the compiler, not
/// hand-written in the trampoline's assembly.
export fn schedThreadRun(entry_raw: u64, arg: u64) callconv(.c) noreturn {
    const entry: *const fn (u64) void = @ptrFromInt(entry_raw);
    entry(arg);
    exit();
}

/// Save/restore the current user thread's vector state around something
/// that clobbers it (a guest run).
pub fn fpSaveCurrent() void {
    const t = thisCpu().current;
    if (t.user_root != 0) arch.thread.fpSave(&t.fp);
}

pub fn fpRestoreCurrent() void {
    const t = thisCpu().current;
    if (t.user_root != 0) arch.thread.fpRestore(&t.fp);
}
