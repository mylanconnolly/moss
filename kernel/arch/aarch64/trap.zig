//! EL1 exception vectors and fault reporting.
//!
//! The vector table has 16 slots of 128 bytes. We run with SPSel=1, so our
//! own exceptions arrive via the "current EL with SPx" slots (4..7); the
//! lower-EL slots are user mode's and the guest's. Each stub saves x0/x1, loads its slot
//! index, and branches to a common path that captures the rest of the frame
//! and calls trapHandler.

const std = @import("std");
const log = @import("../../log.zig");
const mem = @import("../../mem.zig");
const domain = @import("../../domain.zig");
const gic = @import("gic.zig");
const irq = @import("../../irq.zig");
const sched = @import("../../sched.zig");
const smmu = @import("smmu.zig");
const syscall = @import("../../syscall.zig");
const timer = @import("timer.zig");
const ktimer = @import("../../timer.zig");
const uaccess = @import("uaccess.zig");
const vm = @import("vm.zig");

pub const TrapFrame = extern struct {
    regs: [31]u64,
    elr: u64,
    spsr: u64,
    sp_el0: u64,

    /// Syscall argument `i` (x0..x6) and result slot `i` (x0..x7): the
    /// generic dispatcher names slots, the port names registers.
    pub inline fn arg(f: *const TrapFrame, i: usize) u64 {
        return f.regs[i];
    }

    pub inline fn set(f: *TrapFrame, i: usize, v: u64) void {
        f.regs[i] = v;
    }

    pub inline fn pc(f: *const TrapFrame) u64 {
        return f.elr;
    }

    /// The syscall number: x8.
    pub inline fn syscallNumber(f: *const TrapFrame) u64 {
        return f.regs[8];
    }

    /// The four message words of an IPC syscall (slots 1..4).
    pub inline fn msgWords(f: *const TrapFrame) [4]u64 {
        return f.regs[1..5].*;
    }

    pub inline fn setMsgWords(f: *TrapFrame, w: [4]u64) void {
        f.regs[1..5].* = w;
    }
};

comptime {
    std.debug.assert(@sizeOf(TrapFrame) == 272);
}

const stub_template =
    \\.balign 128
    \\        sub     sp, sp, #272
    \\        stp     x0, x1, [sp]
    \\        mov     x0, #{d}
    \\        b       __trap_common
    \\
;

fn allStubs() []const u8 {
    var out: []const u8 = "";
    for (0..16) |kind| {
        out = out ++ std.fmt.comptimePrint(stub_template, .{kind});
    }
    return out;
}

comptime {
    asm (
        \\.section .text.vectors, "ax"
        \\.balign 2048
        \\.global __vectors
        \\__vectors:
        \\
    ++ allStubs() ++
        \\.section .text, "ax"
        \\__trap_common:
        \\        stp     x2, x3, [sp, #16]
        \\        stp     x4, x5, [sp, #32]
        \\        stp     x6, x7, [sp, #48]
        \\        stp     x8, x9, [sp, #64]
        \\        stp     x10, x11, [sp, #80]
        \\        stp     x12, x13, [sp, #96]
        \\        stp     x14, x15, [sp, #112]
        \\        stp     x16, x17, [sp, #128]
        \\        stp     x18, x19, [sp, #144]
        \\        stp     x20, x21, [sp, #160]
        \\        stp     x22, x23, [sp, #176]
        \\        stp     x24, x25, [sp, #192]
        \\        stp     x26, x27, [sp, #208]
        \\        stp     x28, x29, [sp, #224]
        \\        str     x30, [sp, #240]
        \\        mrs     x1, elr_el1
        \\        str     x1, [sp, #248]
        \\        mrs     x1, spsr_el1
        \\        str     x1, [sp, #256]
        \\        mrs     x1, sp_el0
        \\        str     x1, [sp, #264]
        \\        mov     x1, x0
        \\        mov     x0, sp
        \\        bl      trapHandler
        \\        ldr     x1, [sp, #248]
        \\        msr     elr_el1, x1
        \\        ldr     x1, [sp, #256]
        \\        msr     spsr_el1, x1
        \\        ldr     x1, [sp, #264]
        \\        msr     sp_el0, x1
        \\        ldp     x2, x3, [sp, #16]
        \\        ldp     x4, x5, [sp, #32]
        \\        ldp     x6, x7, [sp, #48]
        \\        ldp     x8, x9, [sp, #64]
        \\        ldp     x10, x11, [sp, #80]
        \\        ldp     x12, x13, [sp, #96]
        \\        ldp     x14, x15, [sp, #112]
        \\        ldp     x16, x17, [sp, #128]
        \\        ldp     x18, x19, [sp, #144]
        \\        ldp     x20, x21, [sp, #160]
        \\        ldp     x22, x23, [sp, #176]
        \\        ldp     x24, x25, [sp, #192]
        \\        ldp     x26, x27, [sp, #208]
        \\        ldp     x28, x29, [sp, #224]
        \\        ldr     x30, [sp, #240]
        \\        ldp     x0, x1, [sp]
        \\        add     sp, sp, #272
        \\        eret
    );
}

extern const __vectors: anyopaque;

pub fn init() void {
    asm volatile ("msr vbar_el1, %[addr]"
        :
        : [addr] "r" (@intFromPtr(&__vectors)),
    );
    uaccess.enable();
    // FPEN = 0b11: FP/SIMD untrapped at EL0 and EL1. Userspace owns the
    // vector unit (NEON + hardware AES); the kernel is compiled without
    // FP features and touches the registers only in the scheduler's
    // save/restore stubs (which need the EL1 permission this grants).
    asm volatile (
        \\mrs x8, cpacr_el1
        \\orr x8, x8, #(0x3 << 20)
        \\msr cpacr_el1, x8
        ::: .{ .x8 = true });
    asm volatile ("isb");
}

pub fn enableIrqs() void {
    asm volatile ("msr daifclr, #2");
}

const Kind = enum(u64) {
    cur_sp0_sync,
    cur_sp0_irq,
    cur_sp0_fiq,
    cur_sp0_serror,
    cur_spx_sync,
    cur_spx_irq,
    cur_spx_fiq,
    cur_spx_serror,
    lower64_sync,
    lower64_irq,
    lower64_fiq,
    lower64_serror,
    lower32_sync,
    lower32_irq,
    lower32_fiq,
    lower32_serror,
};

export fn trapHandler(frame: *TrapFrame, kind_raw: u64) callconv(.c) void {
    // An exception taken while this core was in a guest is a guest exit,
    // whatever it is; vm.guestExit hands host interrupts back to us.
    if (sched.thisCpu().vcpu != null) return vm.guestExit(frame, kind_raw);
    const kind: Kind = @enumFromInt(kind_raw);
    switch (kind) {
        .cur_spx_irq, .lower64_irq => handleIrq(),
        .lower64_sync => handleUserSync(frame),
        else => reportFault(frame, kind),
    }
}

pub fn handleIrq() void {
    const intid = gic.acknowledge();
    if (intid == gic.spurious_intid) return;
    if (intid == timer.intid) {
        ktimer.handleIrq();
    } else if (intid == vm.vtimer_ppi) {
        vm.onVirtualTimer(); // a guest's virtual timer, fired at the host
    } else if (intid == gic.resched_sgi) {
        // just here for the preempt below
    } else if (!(intid >= 32 and (smmu.handleIrq(intid) or irq.deliver(intid)))) {
        log.warn("unexpected interrupt {d}", .{intid});
    }
    // EOI before any context switch: a preempted-away thread must not hold
    // this core's active-interrupt state hostage.
    gic.endOfInterrupt(intid);
    sched.preemptIfNeeded();
}

/// Synchronous exception from EL0: a syscall, or a fault — reported to
/// the domain's supervisor as a message when it has one, else the domain
/// is killed here.
fn handleUserSync(frame: *TrapFrame) void {
    const esr = asm volatile ("mrs %[v], esr_el1"
        : [v] "=r" (-> u64),
    );
    const ec: u8 = @truncate(esr >> 26);
    if (ec == 0x15) {
        const t = sched.thisCpu().current;
        t.in_syscall = true;
        syscall.dispatch(frame);
        t.in_syscall = false;
        // A syscall may have made someone runnable on this core (e.g. a
        // reply waking a caller), or teardown may have asked this thread
        // to die: both are honored here, before returning to EL0.
        sched.preemptIfNeeded();
        return;
    }
    const far = asm volatile ("mrs %[v], far_el1"
        : [v] "=r" (-> u64),
    );
    const t = sched.thisCpu().current;
    const d: *domain.Domain = @ptrCast(@alignCast(t.user_ctx.?));
    // A translation fault (DFSC 0b0001xx) on an unpopulated .bss page is
    // not a fault but a page to give; the access is retried.
    if (ec == 0x24 and (esr & 0x3c) == 0x04 and domain.userFault(d, far)) return;
    domain.claimExit(d, 0xdead);
    // Fault-as-message: a supervised domain's faults go to its supervisor,
    // which decides its fate; only unsupervised domains are killed here.
    if (domain.reportFaultToSupervisor(d, esr, far, frame.elr)) unreachable;
    log.warn("domain {s}: fault at EL0 — {s} (esr=0x{x} far=0x{x} elr=0x{x}); killing it", .{
        d.name, ecName(ec), esr, far, frame.elr,
    });
    // A data abort just under the stack is a stack overflow, and the
    // dump should say so rather than leave it to be worked out from the
    // address (the web drill's TLS handshake inside a script function,
    // 2026-09-18; Activity's System tab before it).
    if (far < d.stack_base and d.stack_base - far < (1 << 20)) log.warn("  {d} bytes below the stack base: a stack overflow (user_stack_pages in kernel/domain.zig)", .{d.stack_base - far});
    userBacktrace(d, frame.regs[29]);
    domain.destroy(d);
    sched.exit();
}

/// The faulting thread's frame chain, for a fault whose one PC is not
/// enough: a stack overflow names only the innermost function, and a
/// recursion is only recognizable from the frames above it. x29 links
/// each frame's saved {fp, lr}; the walk stays inside the domain's
/// stack or one of its live windows (a pump stack) and stops at the
/// first frame that is not, so a torn chain costs a short line, never
/// a kernel fault. The innermost and outermost frames are printed; the
/// middle of a deep recursion repeats them (symbolize with `objdump -d`
/// on the program's .elf under .zig-cache, see HACKING).
fn userBacktrace(d: *domain.Domain, fp0: u64) void {
    const shown = 24;
    const kept = 8;
    var first: [shown]u64 = undefined;
    var last: [kept]u64 = undefined;
    var n: usize = 0;
    var fp = fp0;
    while (n < 65536) {
        if (fp == 0 or fp & 0xf != 0) break;
        const in_stack = fp >= d.stack_base and fp + 16 <= d.stack_top;
        if (!in_stack and !domain.windowRangeOk(d, fp, 16, false)) break;
        var pair: [16]u8 = undefined;
        uaccess.copyFromUser(&pair, fp);
        const next = std.mem.readInt(u64, pair[0..8], .little);
        const lr = std.mem.readInt(u64, pair[8..16], .little);
        if (lr == 0) break;
        if (n < shown) first[n] = lr;
        last[n % kept] = lr;
        n += 1;
        if (next <= fp) break;
        fp = next;
    }
    if (n == 0) return;
    var buf: [shown * 12 + 64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print("  user frames ({d}):", .{n}) catch {};
    for (first[0..@min(n, shown)]) |pc| w.print(" {x}", .{pc}) catch {};
    log.warn("{s}", .{w.buffered()});
    if (n > shown) {
        var w2: std.Io.Writer = .fixed(&buf);
        w2.print("  outermost:", .{}) catch {};
        const tail = @min(n - shown, kept);
        var i: usize = n - tail;
        while (i < n) : (i += 1) w2.print(" {x}", .{last[i % kept]}) catch {};
        log.warn("{s}", .{w2.buffered()});
    }
}

fn reportFault(frame: *TrapFrame, kind: Kind) noreturn {
    const esr = asm volatile ("mrs %[v], esr_el1"
        : [v] "=r" (-> u64),
    );
    const far = asm volatile ("mrs %[v], far_el1"
        : [v] "=r" (-> u64),
    );
    const ec: u8 = @truncate(esr >> 26);

    log.print("\n!! EXCEPTION: {t} — {s}\n", .{ kind, ecName(ec) });
    log.print("!! esr=0x{x:0>16} (ec=0x{x}, iss=0x{x}) far=0x{x:0>16}\n", .{
        esr, ec, esr & 0x1ffffff, far,
    });
    log.print("!! elr=0x{x:0>16} spsr=0x{x:0>16}\n", .{ frame.elr, frame.spsr });
    // A permission fault (DFSC 0b0011xx) with PSTATE.PAN set: the kernel
    // reached into user memory outside a uaccess window.
    if (ec == 0x25 and (esr & 0x3c) == 0x0c and frame.spsr & (1 << 22) != 0) {
        log.print("!! privileged access to user memory refused (PAN): a kernel path touched a user page outside a uaccess window\n", .{});
    }
    // The top of the current thread's stack: a foreign exception frame
    // there (an SPSR-looking word, an ELR) names whoever ran on it.
    const cur = sched.thisCpu().current;
    if (cur.stack_pa != 0) {
        const top = mem.physToVirt(cur.stack_pa) + sched.stack_pages * mem.page_size;
        const words: [*]const u64 = @ptrFromInt(top - 0x120);
        log.print("!! thread {s} stack top 0x{x}:", .{ cur.name, top });
        for (0..36) |i| {
            if (i % 4 == 0) log.print("\n!!  -0x{x:0>3}:", .{0x120 - i * 8});
            log.print(" {x:0>16}", .{words[i]});
        }
        log.print("\n", .{});
    }
    var i: usize = 0;
    while (i < 31) : (i += 4) {
        log.print("!!", .{});
        var j: usize = i;
        while (j < @min(i + 4, 31)) : (j += 1) {
            log.print("  x{d:<2}=0x{x:0>16}", .{ j, frame.regs[j] });
        }
        log.print("\n", .{});
    }
    @panic("unhandled kernel exception");
}

fn ecName(ec: u8) []const u8 {
    return switch (ec) {
        0x00 => "unknown reason",
        0x07 => "FP/SIMD access trapped (kernel code must not use FP)",
        0x0e => "illegal execution state",
        0x15 => "SVC from AArch64",
        0x18 => "system register trap",
        0x20 => "instruction abort, lower EL",
        0x21 => "instruction abort, same EL",
        0x22 => "PC alignment fault",
        0x24 => "data abort, lower EL",
        0x25 => "data abort, same EL",
        0x26 => "SP alignment fault",
        0x2c => "FP exception",
        0x2f => "SError",
        0x30, 0x31 => "breakpoint",
        0x3c => "BRK instruction",
        else => "unrecognized exception class",
    };
}
