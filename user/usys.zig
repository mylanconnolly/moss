//! Userspace syscall wrappers, and the port seam of the runtime: the
//! syscall instruction and its register slots, the cycle counter, the
//! memory barrier drivers use, the image header stanza every program
//! carries. Slots: aarch64 x8 = number, x0..x6 args, x0..x7 results;
//! x86_64 rax = number, rdi rsi rdx r10 r8 r9 r12 r13 for both (rcx and
//! r11 belong to the instruction). Slot 0 is the result (a shared.Errno).

const builtin = @import("builtin");
const shared = @import("shared");
const std = @import("std");

const is_x86 = builtin.cpu.arch == .x86_64;

/// The MOSS image header and entry, as the assembly every program opens
/// with: `comptime { asm (usys.imageHeader("name")); }`. The name is the
/// child's domain name (16 bytes, zero-padded) and must match the
/// catalog. Entry: umain(log, chan, arg, blob va, blob len) as a C
/// function — the kernel places the arguments per the port's ABI.
pub fn imageHeader(comptime name: []const u8) []const u8 {
    return imageHeaderStack(name, 0);
}

/// The same, asking the kernel for `stack_pages` of user stack (0 = the
/// kernel's default): what the interpreter hosts open with, since a
/// script's frames plus a TLS handshake outgrow the default.
/// The lowest address a program's stack may reach in an msh call, for
/// `mshl.Limits.stack_floor`: `here` is an address near the top of the
/// stack (the caller's own frame, early in the program), `pages` what
/// the image asked for, and `reserve` what is kept back below a call
/// for the commands a function may run there (a TLS handshake wants
/// more than 120 KB) and for the top of the stack already in use.
pub fn stackFloor(here: usize, comptime pages: usize, comptime reserve: usize) usize {
    return here - (pages * 4096 - reserve);
}

/// More stack for an interpreter whose calls have nested past its own
/// (`mshl.StackSource`): a piece is a buffer of this program's, made
/// and mapped when calls go that deep, unmapped and dropped when they
/// have come back. A program's own stack is paid for whole when it
/// starts, by every program that runs a script; this is paid for only
/// by the one that recurses, and only while it does. Each piece is one
/// of the domain's mapping windows, of which the interpreter asks for
/// a dozen at most.
pub const deep_stack = struct {
    const Piece = struct { va: u64 = 0, handle: u64 = 0 };
    var pieces: [16]Piece = @splat(.{});

    pub fn take(_: *anyopaque, bytes: usize) ?[]align(16) u8 {
        const slot = for (&pieces) |*p| {
            if (p.va == 0) break p;
        } else return null;
        const made = shmCreate((bytes + 4095) / 4096);
        if (made.err != .ok) return null;
        const mapped = shmMap(made.data[0]);
        if (mapped.err != .ok) {
            _ = capDrop(made.data[0]);
            return null;
        }
        slot.* = .{ .va = mapped.data[0], .handle = made.data[0] };
        return @as([*]align(16) u8, @ptrFromInt(mapped.data[0]))[0..bytes];
    }

    pub fn give(_: *anyopaque, piece: []align(16) u8) void {
        for (&pieces) |*p| {
            if (p.va != @intFromPtr(piece.ptr)) continue;
            _ = shmUnmap(p.va);
            _ = capDrop(p.handle);
            p.* = .{};
            return;
        }
    }

    var nothing: u8 = 0;
    pub const ctx: *anyopaque = @ptrCast(&nothing);
};

/// `bytes` of fresh memory for the rest of the program's life, made when
/// first wanted rather than in the image (which every instance pays for
/// at spawn): one shared-memory buffer of this program's own, mapped,
/// its handle dropped (the mapping holds it). One mapping window; null
/// when the domain's quota or windows refuse. The text shaper's scratch
/// and run cache come from here (`FaceFonts.shaper_block`, fontsvc).
pub fn lifeBlock(bytes: usize) ?[]u8 {
    const made = shmCreate((bytes + 4095) / 4096);
    if (made.err != .ok) return null;
    const mapped = shmMap(made.data[0]);
    _ = capDrop(made.data[0]);
    if (mapped.err != .ok) return null;
    return @as([*]u8, @ptrFromInt(mapped.data[0]))[0..bytes];
}

/// The section a program's reserved memory goes in: a static marked
/// `linksection(usys.reserved)` is address space the program owns but is
/// not charged for at spawn. The linker puts it after the rest of the
/// .bss and the image header says where it starts (`commit_size`); the
/// kernel leaves it not committed. The program commits it as it uses it
/// (a `mosslib.commit.Region` over it, or `mem_commit`), and a touch of
/// a page it never committed is a fault. Each reserved static is
/// page-aligned and a whole number of pages (`Region.init` checks), so
/// no page is shared between two regions or with the ordinary .bss.
/// (The name begins `.bss.` so the compiler makes it NOBITS, no bytes
/// in the image, and `~` so the linker script tells it from every other
/// `.bss.*` section, whose names begin with a letter or `_`.)
pub const reserved = ".bss.~reserved";

pub fn imageHeaderStack(comptime name: []const u8, comptime stack_pages: u32) []const u8 {
    if (name.len > 15) @compileError("image name too long: " ++ name);
    return std.fmt.comptimePrint(
        \\.section .text.uhdr, "ax"
        \\.global __uhdr
        \\__uhdr:
        \\        .ascii  "MOSS"
        \\        .4byte  {d}
        \\        .quad   __utext_size
        \\        .quad   __uload_size
        \\        .quad   __ucommit_size
        \\        .quad   __umem_size
        \\        .ascii  "{s}"
        \\        .space  {d}
        \\.global _ustart
        \\_ustart:
        \\        {s} umain
    , .{ stack_pages, name, 16 - name.len, if (is_x86) "jmp" else "b" });
}

/// Order memory against a device: the virtio rings' descriptor and
/// index writes before the doorbell, the used index before its entry.
pub inline fn barrier() void {
    if (is_x86) {
        asm volatile ("mfence" ::: .{ .memory = true });
    } else {
        asm volatile ("dmb ish" ::: .{ .memory = true });
    }
}

/// The kernel takes a line of up to 256 bytes and refuses a longer one;
/// a line that is too long is cut here, not lost — a page's URL in a
/// log line hid the very reload loop it was meant to show (2026-10-09).
pub const log_line_max: usize = 256;

/// How much this program says (shared.LogLevel): set once, by
/// boot.take, from what its starter told it. `log` is a line at
/// `info`; `warn` is said whatever the level; `debugOn` guards what is
/// only worth gathering or saying for whoever is debugging it.
pub var log_level: shared.LogLevel = .info;

pub inline fn debugOn() bool {
    return log_level == .debug;
}

pub fn log(handle: u64, msg: []const u8) shared.Errno {
    if (log_level == .warn) return .ok;
    return warn(handle, msg);
}

pub fn warn(handle: u64, msg: []const u8) shared.Errno {
    const n = @min(msg.len, log_line_max);
    return @enumFromInt(syscall3(.log, handle, @intFromPtr(msg.ptr), n));
}

pub fn debug(handle: u64, msg: []const u8) shared.Errno {
    if (log_level != .debug) return .ok;
    return warn(handle, msg);
}

/// The kernel's tick, the unit of `sleep` and `timerArm`: a tenth of
/// a second (kernel/timer.zig). Ask in milliseconds and convert.
pub const tick_ms: u64 = 10;

/// Milliseconds as ticks, rounded up, never zero.
pub fn msToTicks(ms: u64) u64 {
    return @max((ms + tick_ms - 1) / tick_ms, 1);
}

pub fn sleep(ticks: u64) void {
    _ = syscall3(.sleep, ticks, 0, 0);
}

pub fn sleepMs(ms: u64) void {
    sleep(msToTicks(ms));
}

pub fn yield() void {
    _ = syscall3(.yield, 0, 0, 0);
}

pub fn exit(code: u64) noreturn {
    _ = syscall3(.exit, code, 0, 0);
    unreachable;
}

pub const IpcResult = struct {
    err: shared.Errno,
    data: [4]u64,
    cap: u64,
    /// recv only: the badge of the cap the caller invoked.
    badge: u64 = 0,
    /// recv only: the reply token (deferred replies name their caller).
    token: u64 = 0,
};

/// Synchronous call: send a typed message (+ optional cap), block for the
/// typed reply. This is the client-side stub: encode/decode come straight
/// from the protocol types in shared/.
pub fn callTyped(
    comptime Req: type,
    comptime Rep: type,
    channel: u64,
    req: Req,
    send_cap: u64,
) union(enum) { ok: Rep, err: shared.Errno } {
    const words = shared.encodeMsg(Req, req);
    const r = syscall6(.call, channel, words[0], words[1], words[2], words[3], send_cap);
    if (r.err != .ok) return .{ .err = r.err };
    const rep = shared.decodeMsg(Rep, r.data) orelse return .{ .err = .bad_arg };
    return .{ .ok = rep };
}

/// Like callTyped but also surfaces a cap attached to the reply.
pub fn callTypedCap(
    comptime Req: type,
    comptime Rep: type,
    channel: u64,
    req: Req,
    send_cap: u64,
) union(enum) { ok: struct { rep: Rep, cap: u64 }, err: shared.Errno } {
    const words = shared.encodeMsg(Req, req);
    const r = syscall6(.call, channel, words[0], words[1], words[2], words[3], send_cap);
    if (r.err != .ok) return .{ .err = r.err };
    const rep = shared.decodeMsg(Rep, r.data) orelse return .{ .err = .bad_arg };
    return .{ .ok = .{ .rep = rep, .cap = r.cap } };
}

pub fn recvMsg(channel: u64) IpcResult {
    return syscall6(.recv, channel, 0, 0, 0, 0, 0);
}

/// Raw-word call/reply for proxies that forward messages verbatim.
pub fn callRaw(channel: u64, w: [4]u64, send_cap: u64) IpcResult {
    return syscall6(.call, channel, w[0], w[1], w[2], w[3], send_cap);
}

pub fn replyRaw(channel: u64, w: [4]u64, send_cap: u64) shared.Errno {
    return syscall7(.reply, channel, w[0], w[1], w[2], w[3], send_cap, 0).err;
}

/// Reply to a specific pending caller (its recv token), for servers that
/// hold several calls open.
pub fn replyRawTo(channel: u64, w: [4]u64, send_cap: u64, token: u64) shared.Errno {
    return syscall7(.reply, channel, w[0], w[1], w[2], w[3], send_cap, token).err;
}

pub fn replyTypedTo(comptime Rep: type, channel: u64, rep: Rep, send_cap: u64, token: u64) shared.Errno {
    const words = shared.encodeMsg(Rep, rep);
    return syscall7(.reply, channel, words[0], words[1], words[2], words[3], send_cap, token).err;
}

/// Start another thread in this domain running `f(arg)` on `stack` (the
/// domain's own memory, 16-byte aligned end); it exits when f returns.
pub fn threadCreate(f: *const fn (u64) callconv(.c) void, arg: u64, stack: []u8) shared.Errno {
    const top = (@intFromPtr(stack.ptr) + stack.len) & ~@as(u64, 15);
    return syscall6(.thread_create, @intFromPtr(&threadTrampoline), @intFromPtr(f), arg, top, 0, 0).err;
}

fn threadTrampoline(fnp: u64, arg: u64) callconv(.c) noreturn {
    const f: *const fn (u64) callconv(.c) void = @ptrFromInt(fnp);
    f(arg);
    _ = syscall3(.thread_exit, 0, 0, 0);
    unreachable;
}

/// timer_arm: signal `notif` with `bits` every `period` ticks (0 disarms).
pub fn timerArm(notif: u64, period: u64, bits: u64) shared.Errno {
    return @enumFromInt(syscall3(.timer_arm, notif, period, bits));
}

/// image_h: an shm cap holding a staged MOSS image (see loader.zig).
/// limits: kobj KB | user KB << 32 (0 = defaults); the child's budgets are
/// a slice of the caller's.
pub fn spawn(spawner: u64, image_h: u64, arg: u64, chan: u64, flags: u64, limits: u64) IpcResult {
    return syscall6(.spawn, spawner, image_h, arg, chan, flags, limits);
}

/// spawn with a CPU budget/partition too: `cpu` = permille of one core
/// per period | core mask << 16 (see shared.Syscall.spawn).
pub fn spawnCpu(spawner: u64, image_h: u64, arg: u64, chan: u64, flags: u64, limits: u64, cpu: u64) IpcResult {
    return syscall7(.spawn, spawner, image_h, arg, chan, flags, limits, cpu);
}

pub fn cpuBudget(permille: u64, cores: u64) u64 {
    return (permille & 0xffff) | (cores << 16);
}

pub fn kbLimits(kobj_kb: u64, user_kb: u64) u64 {
    return kobj_kb | (user_kb << 32);
}

/// chan_create: data[0] = side A handle, data[1] = side B handle.
pub fn chanCreate() IpcResult {
    return syscall6(.chan_create, 0, 0, 0, 0, 0, 0);
}

/// domain_stat: data[0] = shared.DomainState, data[1] = exit code,
/// data[2] = kobj used KB << 32 | limit KB, data[3] = the same for user
/// memory.
pub fn domainStat(ctl: u64) IpcResult {
    return syscall6(.domain_stat, ctl, 0, 0, 0, 0, 0);
}

/// domain_stat's resource view: data[0] = state | live threads << 8,
/// data[1] = lifetime CPU cycles, data[2] / data[3] = the memory words.
pub fn domainUsage(ctl: u64) IpcResult {
    return syscall6(.domain_stat, ctl, 1, 0, 0, 0, 0);
}

pub fn domainDestroy(ctl: u64) shared.Errno {
    return @enumFromInt(syscall3(.domain_destroy, ctl, 0, 0));
}

pub fn watchDeaths(notif: u64) shared.Errno {
    return @enumFromInt(syscall3(.watch_deaths, notif, 0, 0));
}

pub fn capDrop(handle: u64) shared.Errno {
    return @enumFromInt(syscall3(.cap_drop, handle, 0, 0));
}

/// mmio_map: data[0] = va, data[1] = bytes.
/// mmio_map(device): data[0] = BAR va, data[1] = BAR bytes, data[2] =
/// PCI config page va, data[3] = BAR index.
pub fn mmioMap(handle: u64) IpcResult {
    return syscall6(.mmio_map, handle, 0, 0, 0, 0, 0);
}

/// The same, read-only: a store through it faults this program and
/// never reaches the device.
pub fn mmioMapReadOnly(handle: u64) IpcResult {
    return syscall6(.mmio_map, handle, shared.mmio_read_only, 0, 0, 0, 0);
}

/// device_info(device): data[0] = DeviceKind, data[1] = requester id,
/// data[2] = BAR bytes, data[3] = the word its describer attached (a
/// platform network card's address: `shared.macIdent`), 0 for none.
pub fn deviceInfo(handle: u64) IpcResult {
    return syscall6(.device_info, handle, 0, 0, 0, 0, 0);
}

/// vm_create(hypervisor, pages): data[0] = vm handle, data[1] = guest RAM va.
pub fn vmCreate(hyp: u64, pages: u64, vcpus: u64) IpcResult {
    return syscall6(.vm_create, hyp, pages, vcpus, 0, 0, 0);
}

/// vm_run(vm, vcpu, resume_value): data[0] = VmExit, data[1..4] = details.
pub fn vmRun(vm: u64, vcpu: u64, resume_value: u64) IpcResult {
    return syscall6(.vm_run, vm, vcpu, resume_value, 0, 0, 0);
}

pub fn vmSet(vm: u64, pc: u64, x0: u64) shared.Errno {
    return @enumFromInt(syscall3(.vm_set, vm, pc, x0));
}

/// vm_set with the extras an x86_64 guest needs: its page tables (0 =
/// the VM's shared ones) and its stack.
pub fn vmSetX(vm: u64, pc: u64, arg: u64, cr3: u64, rsp: u64) shared.Errno {
    return syscall6(.vm_set, vm, pc, arg, cr3, rsp, 0).err;
}

/// vmSetX for another vCPU (after vm_cpu_on brought it online).
pub fn vmSetVcpu(vm: u64, vcpu: u64, pc: u64, arg: u64, cr3: u64, rsp: u64) shared.Errno {
    return syscall6(.vm_set, vm, pc, arg, cr3, rsp, vcpu).err;
}

/// window_map(window, page_offset, pages): data[0] = va (0 for an
/// enquiry with pages 0), data[1] = base pa, data[2] = size.
pub fn windowMap(window: u64, page_off: u64, pages: u64) IpcResult {
    return syscall6(.window_map, window, page_off, pages, 0, 0, 0);
}

/// device_register(ecam, sid, kind, bar_pa, bar_len, pin|bar_index<<8):
/// data[0] = device handle, data[1] = the message interrupt id (0 =
/// none), data[2] = the doorbell address, data[3] = the data word the
/// device writes to it.
/// console_claim(uart device): data[0] = the log offset to read from.
pub fn consoleClaim(uart: u64) IpcResult {
    return syscall6(.console_claim, uart, 0, 0, 0, 0, 0);
}

/// console_read(uart device, from, buf): data[0] = bytes copied,
/// data[1] = their offset, data[2] = the log's head.
pub fn consoleRead(uart: u64, from: u64, buf: []u8) IpcResult {
    return syscall6(.console_read, uart, from, @intFromPtr(buf.ptr), buf.len, 0, 0);
}

/// platform_register(platform, kind, mmio_pa, mmio_len, intid):
/// data[0] = the device handle.
pub fn platformRegister(platform: u64, kind: u64, mmio_pa: u64, mmio_len: u64, intid: u64, ident: u64) IpcResult {
    return syscall6(.platform_register, platform, kind, mmio_pa, mmio_len, intid, ident);
}

/// devicetree_map(platform): data[0] = the blob's address (read-only),
/// data[1] = its length.
pub fn devicetreeMap(platform: u64) IpcResult {
    return syscall6(.devicetree_map, platform, 0, 0, 0, 0, 0);
}

/// boot_args(platform, buf): the bytes of firmware's boot arguments
/// that fit, or none.
pub fn bootArgs(platform: u64, buf: []u8) []const u8 {
    const r = syscall6(.boot_args, platform, @intFromPtr(buf.ptr), buf.len, 0, 0, 0);
    return if (r.err == .ok) buf[0..@min(r.data[0], buf.len)] else buf[0..0];
}

/// dma_window(device): data[0] = CPU address, data[1] = size, data[2] =
/// bus address of the block kept for the link's DMA.
/// dma_shm: data[0] = an shm handle, data[1] = the device's address
/// for its first byte (contiguous; mapped uncached).
pub fn dmaShm(device: u64, pages: u64) IpcResult {
    return syscall6(.dma_shm, device, pages, 0, 0, 0, 0);
}

/// dma_confine(device, framebuffer, on): data[0] = the IOMMU's control
/// register after, data[1] = 1 when it was already so.
pub fn dmaConfine(device: u64, framebuffer: u64, on: bool) IpcResult {
    return syscall6(.dma_confine, device, framebuffer, @intFromBool(on), 0, 0, 0);
}

/// dma_refused(device): data[0] = refusals since boot, data[1] = the
/// last one's address, data[2] = 1 while the IOMMU translates.
pub fn dmaRefused(device: u64) IpcResult {
    return syscall6(.dma_refused, device, 0, 0, 0, 0, 0);
}

pub fn dmaWindow(device: u64) IpcResult {
    return syscall6(.dma_window, device, 0, 0, 0, 0, 0);
}

pub fn deviceRegister(ecam: u64, sid: u64, kind: u64, bar_pa: u64, bar_len: u64, pin_bar: u64) IpcResult {
    return syscall6(.device_register, ecam, sid, kind, bar_pa, bar_len, pin_bar);
}

pub fn vmCpuOn(vm: u64, vcpu: u64, entry: u64, ctx: u64) shared.Errno {
    return syscall6(.vm_cpu_on, vm, vcpu, entry, ctx, 0, 0).err;
}

pub fn vmAttachDevice(vm: u64, dev: u64, bar_ipa: u64, vintid: u64) shared.Errno {
    return syscall6(.vm_attach_device, vm, dev, bar_ipa, vintid, 0, 0).err;
}

pub fn irqBind(handle: u64, notif: u64, offset: u64) shared.Errno {
    return @enumFromInt(syscall3(.irq_bind, handle, notif, offset));
}

pub fn irqAck(handle: u64, offset: u64) shared.Errno {
    return @enumFromInt(syscall3(.irq_ack, handle, offset, 0));
}

/// dma_alloc: data[0] = va, data[1] = device address.
pub fn dmaAlloc(pages: u64) IpcResult {
    return syscall6(.dma_alloc, pages, 0, 0, 0, 0, 0);
}

pub fn notifyBind(handle: u64) shared.Errno {
    return @enumFromInt(syscall3(.notify_bind, handle, 0, 0));
}

/// chan_mint: data[1] = the badged channel_b handle.
pub fn chanMint(chan_a: u64, badge: u64) IpcResult {
    return syscall6(.chan_mint, chan_a, badge, 0, 0, 0, 0);
}

/// Do two channel caps (either side, any badge) name the same channel?
/// False when either is not a channel cap of this domain. A service
/// checks a client-handed cap against one it was granted at setup before
/// it calls on it — see Syscall.chan_same.
/// cap_kind: what one of our own capabilities is, or null for no cap.
pub fn capKind(h: u64) ?shared.CapKind {
    const r = syscall6(.cap_kind, h, 0, 0, 0, 0, 0);
    if (r.err != .ok) return null;
    return std.enums.fromInt(shared.CapKind, r.data[0]) orelse .none;
}

pub fn chanSame(a: u64, b: u64) bool {
    const r = syscall6(.chan_same, a, b, 0, 0, 0, 0);
    return r.err == .ok and r.data[0] == 1;
}

/// The cycle counter: the virtual counter (EL0 access enabled by the
/// kernel) or the TSC.
pub fn cycles() u64 {
    if (is_x86) {
        var lo: u32 = undefined;
        var hi: u32 = undefined;
        asm volatile ("rdtsc"
            : [lo] "={eax}" (lo),
              [hi] "={edx}" (hi),
        );
        return (@as(u64, hi) << 32) | lo;
    }
    return asm volatile (
        \\isb
        \\mrs %[v], cntvct_el0
        : [v] "=r" (-> u64),
    );
}

/// Monotonic milliseconds from the cycle counter: the clock UI timing
/// (double clicks, hover delays) reads, the same one everywhere.
pub fn nowMs() u64 {
    return cycles() / @max(cycleHz() / 1000, 1);
}

var cycle_hz_cached: u64 = 0;

/// The counter's rate: a register on aarch64; on x86_64 the kernel says
/// (the loader measured it), once.
pub fn cycleHz() u64 {
    if (is_x86) {
        if (cycle_hz_cached == 0) cycle_hz_cached = syscall6(.cycle_hz, 0, 0, 0, 0, 0, 0).data[0];
        return cycle_hz_cached;
    }
    return asm ("mrs %[v], cntfrq_el0"
        : [v] "=r" (-> u64),
    );
}

pub fn replyTyped(comptime Rep: type, channel: u64, rep: Rep, send_cap: u64) shared.Errno {
    const words = shared.encodeMsg(Rep, rep);
    return syscall6(.reply, channel, words[0], words[1], words[2], words[3], send_cap).err;
}

pub fn notifyCreate() IpcResult {
    return syscall6(.notify_create, 0, 0, 0, 0, 0, 0);
}

pub fn notifySignal(handle: u64, bits: u64) shared.Errno {
    return @enumFromInt(syscall3(.notify_signal, handle, bits, 0));
}

pub fn notifyWait(handle: u64) IpcResult {
    return syscall6(.notify_wait, handle, 0, 0, 0, 0, 0);
}

pub fn shmCreate(pages: u64) IpcResult {
    return syscall6(.shm_create, pages, 0, 0, 0, 0, 0);
}

/// shm_map: data[0] = va, data[1] = pages.
pub fn shmMap(handle: u64) IpcResult {
    return syscall6(.shm_map, handle, 0, 0, 0, 0, 0);
}

/// Undo an shm_map: the window at `va` is gone and its ref released.
pub fn shmUnmap(va: u64) shared.Errno {
    return @enumFromInt(syscall3(.shm_unmap, va, 0, 0));
}

/// mem_commit: make `mem` (page-aligned, inside this program's .bss)
/// committed — charged to this domain's account chain, a frame set
/// aside per page, reading as zero. data[0] = pages that became
/// committed; on no_space, data[0] says why (1 an account, 2 the
/// machine's frames, 3 the kernel-object account).
pub fn memCommit(mem: []align(4096) u8) IpcResult {
    return memCommitAt(@intFromPtr(mem.ptr), mem.len);
}

/// mem_commit by address (an address the kernel refuses is bad_arg).
pub fn memCommitAt(va: u64, len: u64) IpcResult {
    return syscall6(.mem_commit, va, len, 0, 0, 0, 0);
}

/// mem_decommit: give `mem` back (frames and charge); touching it is a
/// fault until it is committed again. data[0] = pages given back.
pub fn memDecommit(mem: []align(4096) u8) IpcResult {
    return memDecommitAt(@intFromPtr(mem.ptr), mem.len);
}

/// mem_decommit by address.
pub fn memDecommitAt(va: u64, len: u64) IpcResult {
    return syscall6(.mem_decommit, va, len, 0, 0, 0, 0);
}

/// The kernel's calls as a `mosslib.commit.Region`'s ops: a region over
/// a reserved static (`reserved`) commits and gives back through these.
/// A range the kernel calls bad (not this program's .bss) is a program
/// error, not a refusal: it panics.
pub const commit_ops: commit.Ops = .{ .commit = commitOp, .decommit = decommitOp };

const commit = @import("mosslib").commit;

fn commitOp(va: usize, len: usize) commit.Refusal!void {
    const r = memCommitAt(va, len);
    switch (r.err) {
        .ok => return,
        .no_space => return switch (r.data[0]) {
            1 => commit.Refusal.AccountFull,
            2 => commit.Refusal.FramesPromised,
            else => commit.Refusal.KobjFull,
        },
        else => @panic("mem_commit refused a region's range"),
    }
}

fn decommitOp(va: usize, len: usize) bool {
    return memDecommitAt(va, len).err == .ok;
}

/// A reserved static committed whole the first time it is needed: a
/// table, a stack or a cache that only some of the programs built from
/// an image ever use (the msh runtime's GUI fields, its page host's
/// thread). The static is `align(4096) linksection(reserved)`; its
/// length is rounded up to whole pages, which are its own (the next
/// reserved static starts on a page). A refusal is the caller's to
/// handle; nothing is committed by it. Idempotent and safe from two
/// threads at once (a page committed twice is committed once).
pub const Once = struct {
    done: std.atomic.Value(bool) = .init(false),

    pub fn ensure(o: *Once, mem: []align(4096) u8) commit.Refusal!void {
        if (o.done.load(.acquire)) return;
        const len = std.mem.alignForward(usize, mem.len, 4096);
        try commitOp(@intFromPtr(mem.ptr), len);
        o.done.store(true, .release);
    }

    pub fn ready(o: *const Once) bool {
        return o.done.load(.acquire);
    }
};

/// A region over a reserved static: `mem` is page-aligned and whole
/// pages, `bits` its map (`commit.Region.bitsFor`).
pub fn reservedRegion(mem: []align(4096) u8, bits: []u64) commit.Region {
    return commit.Region.init(mem, bits, &commit_ops);
}

/// domain_list: data[0] = DomainRec count written into buf.
pub const LogRead = struct { n: usize, start: u64, head: u64 };

/// log_read: the recent machine log from offset `from` into `buf` (at
/// most 2048 bytes a call, whole lines); null without the authority.
pub fn logRead(introspect_h: u64, from: u64, buf: []u8) ?LogRead {
    const r = syscall6(.log_read, introspect_h, from, @intFromPtr(buf.ptr), buf.len, 0, 0);
    if (r.err != .ok) return null;
    return .{ .n = @intCast(r.data[0]), .start = r.data[1], .head = r.data[2] };
}

/// log_read with a selector (`shared.keptring`): 1 the previous boot's
/// records from the kept ring, `pos text` lines from `from`; 2 a
/// `keptring.Info`; 3 release the previous boot's records.
pub fn logReadSel(introspect_h: u64, from: u64, buf: []u8, which: u64) ?LogRead {
    const r = syscall6(.log_read, introspect_h, from, @intFromPtr(buf.ptr), buf.len, which, 0);
    if (r.err != .ok) return null;
    return .{ .n = @intCast(r.data[0]), .start = r.data[1], .head = r.data[2] };
}

pub fn domainList(spawner_h: u64, buf: []u8) IpcResult {
    return syscall6(.domain_list, spawner_h, @intFromPtr(buf.ptr), buf.len, 0, 0, 0);
}

/// sysinfo: data[0] = free bytes (less those promised to committed
/// memory: what can still be had), data[1] = total bytes,
/// data[2] = online cores, data[3] = uptime ticks.
pub fn sysInfo(spawner_h: u64) IpcResult {
    return syscall6(.sysinfo, spawner_h, 0, 0, 0, 0, 0);
}

/// sysinfo's buffer form: shared.SysStats words into `buf`; data[0] =
/// the word count written.
pub fn sysStats(spawner_h: u64, buf: []u64) IpcResult {
    return syscall6(.sysinfo, spawner_h, @intFromPtr(buf.ptr), buf.len * 8, 0, 0, 0);
}

pub const Clock = struct { boot_epoch_ms: u64, source: shared.ClockSource };

/// clock_get: the Unix time of boot in milliseconds (0 = unknown) and
/// where it came from; wall time is boot_epoch_ms + the cycle counter's
/// milliseconds. No authority needed.
pub fn clockGet() Clock {
    const r = syscall6(.clock_get, 0, 0, 0, 0, 0, 0);
    return .{ .boot_epoch_ms = r.data[0], .source = std.enums.fromInt(shared.ClockSource, r.data[1]) orelse .none };
}

/// clock_set: with the `clock` grant, say when boot was (Unix ms).
pub fn clockSet(clock_h: u64, boot_epoch_ms: u64) shared.Errno {
    return @enumFromInt(syscall3(.clock_set, clock_h, boot_epoch_ms, 0));
}

/// Wall time now in Unix milliseconds, or null when nobody knows yet.
pub fn wallMs() ?u64 {
    const c = clockGet();
    if (c.source == .none) return null;
    const hz = cycleHz();
    if (hz == 0) return c.boot_epoch_ms;
    return c.boot_epoch_ms + cycles() / (hz / 1000);
}

/// getrandom: fill buf (1..rng_max_request bytes) from the kernel CSPRNG.
/// bad_state until the entropy driver has seeded the pool.
pub fn getrandom(buf: []u8) shared.Errno {
    return @enumFromInt(syscall3(.getrandom, @intFromPtr(buf.ptr), buf.len, 0));
}

/// rng_seed: feed hardware entropy into the kernel pool (entropy cap).
pub fn rngSeed(entropy_h: u64, bytes: []const u8) shared.Errno {
    return @enumFromInt(syscall3(.rng_seed, entropy_h, @intFromPtr(bytes.ptr), bytes.len));
}

fn syscall3(nr: shared.Syscall, a0: u64, a1: u64, a2: u64) u64 {
    if (is_x86) {
        return asm volatile ("syscall"
            : [ret] "={rdi}" (-> u64),
            : [nr] "{rax}" (@intFromEnum(nr)),
              [a0] "{rdi}" (a0),
              [a1] "{rsi}" (a1),
              [a2] "{rdx}" (a2),
            : .{ .rcx = true, .r11 = true, .memory = true });
    }
    return asm volatile ("svc #0"
        : [ret] "={x0}" (-> u64),
        : [nr] "{x8}" (@intFromEnum(nr)),
          [a0] "{x0}" (a0),
          [a1] "{x1}" (a1),
          [a2] "{x2}" (a2),
        : .{ .memory = true });
}

fn syscall6(nr: shared.Syscall, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) IpcResult {
    return syscall7(nr, a0, a1, a2, a3, a4, a5, 0);
}

/// x0..x6 in, x0..x7 out: the reply token rides x6 in and x7 out.
fn syscall7(nr: shared.Syscall, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64, a6: u64) IpcResult {
    var r0: u64 = undefined;
    var r1: u64 = undefined;
    var r2: u64 = undefined;
    var r3: u64 = undefined;
    var r4: u64 = undefined;
    var r5: u64 = undefined;
    var r6: u64 = undefined;
    var r7: u64 = undefined;
    if (is_x86) {
        asm volatile ("syscall"
            : [r0] "={rdi}" (r0),
              [r1] "={rsi}" (r1),
              [r2] "={rdx}" (r2),
              [r3] "={r10}" (r3),
              [r4] "={r8}" (r4),
              [r5] "={r9}" (r5),
              [r6] "={r12}" (r6),
              [r7] "={r13}" (r7),
            : [nr] "{rax}" (@intFromEnum(nr)),
              [a0] "{rdi}" (a0),
              [a1] "{rsi}" (a1),
              [a2] "{rdx}" (a2),
              [a3] "{r10}" (a3),
              [a4] "{r8}" (a4),
              [a5] "{r9}" (a5),
              [a6] "{r12}" (a6),
            : .{ .rcx = true, .r11 = true, .memory = true });
        return .{ .err = @enumFromInt(r0), .data = .{ r1, r2, r3, r4 }, .cap = r5, .badge = r6, .token = r7 };
    }
    asm volatile ("svc #0"
        : [r0] "={x0}" (r0),
          [r1] "={x1}" (r1),
          [r2] "={x2}" (r2),
          [r3] "={x3}" (r3),
          [r4] "={x4}" (r4),
          [r5] "={x5}" (r5),
          [r6] "={x6}" (r6),
          [r7] "={x7}" (r7),
        : [nr] "{x8}" (@intFromEnum(nr)),
          [a0] "{x0}" (a0),
          [a1] "{x1}" (a1),
          [a2] "{x2}" (a2),
          [a3] "{x3}" (a3),
          [a4] "{x4}" (a4),
          [a5] "{x5}" (a5),
          [a6] "{x6}" (a6),
        : .{ .memory = true });
    return .{ .err = @enumFromInt(r0), .data = .{ r1, r2, r3, r4 }, .cap = r5, .badge = r6, .token = r7 };
}
