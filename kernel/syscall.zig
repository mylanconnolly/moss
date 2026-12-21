//! Syscall dispatch. Numbers and errnos live in shared/ (the IDL); the ABI
//! is x8 = number, x0..x5 = arguments, x0 = result.
//!
//! Authority comes from capabilities, not from being a process: sys_log
//! demands a debug_log cap from the caller's table, validated by slot,
//! generation, and type. A domain spawned without the grant cannot log,
//! full stop.

const std = @import("std");
const arch = @import("arch.zig");
const timer = @import("timer.zig");
const cap = @import("cap.zig");
const domain = @import("domain.zig");
const clock = @import("clock.zig");
const ipc = @import("ipc.zig");
const irq = @import("irq.zig");
const log = @import("log.zig");
const trace = @import("trace.zig");
const pci = @import("pci.zig");
const pmem = @import("pmem.zig");
const rng = @import("rng.zig");
const sched = @import("sched.zig");
const shared = @import("shared");
const build_options = @import("build_options");

pub fn dispatch(frame: *arch.trap.TrapFrame) void {
    const t = sched.thisCpu().current;
    const d: *domain.Domain = @ptrCast(@alignCast(t.user_ctx orelse {
        frame.set(0, errno(.nosys));
        return;
    }));
    const nr: shared.Syscall = @enumFromInt(frame.syscallNumber());
    frame.set(0, switch (nr) {
        .log => sysLog(d, frame.arg(0), frame.arg(1), frame.arg(2)),
        .yield => blk: {
            sched.yield();
            break :blk errno(.ok);
        },
        .sleep => blk: {
            sched.sleep(@min(frame.arg(0), 60 * 10));
            break :blk errno(.ok);
        },
        .exit => sysExit(d, frame.arg(0)),
        .call => sysCall(d, frame),
        .recv => sysRecv(d, frame),
        .reply => sysReply(d, frame),
        .notify_create => sysNotifyCreate(d, frame),
        .notify_signal => sysNotifySignal(d, frame.arg(0), frame.arg(1)),
        .notify_wait => sysNotifyWait(d, frame),
        .shm_create => sysShmCreate(d, frame),
        .shm_map => sysShmMap(d, frame),
        .shm_unmap => sysShmUnmap(d, frame.arg(0)),
        .spawn => sysSpawn(d, frame),
        .chan_create => sysChanCreate(d, frame),
        .domain_stat => sysDomainStat(d, frame),
        .domain_destroy => sysDomainDestroy(d, frame.arg(0)),
        .watch_deaths => sysWatchDeaths(d, frame.arg(0)),
        .cap_drop => sysCapDrop(d, frame.arg(0)),
        .mmio_map => sysMmioMap(d, frame),
        .device_info => sysDeviceInfo(d, frame),
        .vm_create => sysVmCreate(d, frame),
        .vm_run => sysVmRun(d, frame),
        .vm_set => sysVmSet(d, frame),
        .vm_attach_device => sysVmAttachDevice(d, frame),
        .window_map => sysWindowMap(d, frame),
        .vm_cpu_on => sysVmCpuOn(d, frame),
        .device_register => sysDeviceRegister(d, frame),
        .platform_register => sysPlatformRegister(d, frame),
        .devicetree_map => sysDevicetreeMap(d, frame),
        .boot_args => sysBootArgs(d, frame),
        .dma_window => sysDmaWindow(d, frame),
        .console_claim => sysConsoleClaim(d, frame),
        .console_read => sysConsoleRead(d, frame),
        .irq_bind => sysIrqBind(d, frame.arg(0), frame.arg(1), frame.arg(2)),
        .irq_ack => sysIrqAck(d, frame.arg(0), frame.arg(1)),
        .dma_alloc => sysDmaAlloc(d, frame),
        .dma_shm => sysDmaShm(d, frame),
        .dma_confine => sysDmaConfine(d, frame),
        .dma_refused => sysDmaRefused(d, frame),
        .notify_bind => sysNotifyBind(d, frame.arg(0)),
        .chan_mint => sysChanMint(d, frame),
        .chan_same => sysChanSame(d, frame),
        .cap_kind => sysCapKind(d, frame),
        .domain_list => sysDomainList(d, frame),
        .log_read => sysLogRead(d, frame),
        .sysinfo => sysSysinfo(d, frame),
        .getrandom => sysGetrandom(d, frame.arg(0), frame.arg(1)),
        .rng_seed => sysRngSeed(d, frame.arg(0), frame.arg(1), frame.arg(2)),
        .timer_arm => sysTimerArm(d, frame.arg(0), frame.arg(1), frame.arg(2)),
        .thread_create => sysThreadCreate(d, frame.arg(0), frame.arg(1), frame.arg(2), frame.arg(3)),
        .thread_exit => sched.exit(),
        .cycle_hz => blk: {
            frame.set(1, arch.cpu.cycleHz());
            break :blk errno(.ok);
        },
        .clock_get => blk: {
            const c = clock.get();
            frame.set(1, c.boot_epoch_ms);
            frame.set(2, @intFromEnum(c.source));
            break :blk errno(.ok);
        },
        .clock_set => sysClockSet(d, frame.arg(0), frame.arg(1)),
        .mem_commit => sysMemCommit(d, frame),
        .mem_decommit => sysMemDecommit(d, frame),
        _ => errno(.nosys),
    });
}

fn sysNotifyBind(d: *domain.Domain, handle_bits: u64) u64 {
    const h: shared.Handle = @bitCast(handle_bits);
    const obj = d.captable.?.lookup(h, .notification) orelse return errno(.bad_handle);
    ipc.bindNotification(@ptrFromInt(obj), sched.thisCpu().current);
    return errno(.ok);
}

// ---------------------------------------------------------------- drivers

fn sysMmioMap(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    const idx = d.captable.?.lookup(h, .device) orelse return errno(.bad_handle);
    const dev = &pci.devices[idx];
    if (dev.bar_len == 0) return errno(.bad_state);
    const pages = (dev.bar_len + 4095) / 4096;
    const flags = frame.arg(1);
    if (flags & ~shared.mmio_read_only != 0) return errno(.bad_arg);
    // Read-only is the caller's to ask and the page tables' to hold:
    // whatever the program then does, no store of its reaches the device.
    const ro = flags & shared.mmio_read_only != 0;
    const va = (if (ro) domain.mapMmioReadOnly(d, dev.bar_pa, pages) else if (dev.kind == .framebuffer) domain.mapFramebuffer(d, dev.bar_pa, pages) else domain.mapMmio(d, dev.bar_pa, pages)) catch return errno(.no_space);
    // A platform device has no configuration space.
    const cfg = if (dev.cfg_pa == 0) 0 else (if (ro) domain.mapMmioReadOnly(d, dev.cfg_pa, 1) else domain.mapMmio(d, dev.cfg_pa, 1)) catch return errno(.no_space);
    frame.set(1, va);
    frame.set(2, pages * 4096);
    frame.set(3, cfg);
    frame.set(4, dev.bar_index);
    return errno(.ok);
}

fn sysVmCreate(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    _ = d.captable.?.lookup(h, .hypervisor) orelse return errno(.denied);
    const pages = frame.arg(1);
    if (pages == 0 or pages > arch.vm.max_ram_pages) return errno(.bad_arg);
    const m = arch.vm.create(@ptrCast(d), &d.kobj, &d.user_mem, pages, frame.arg(2)) catch |e| return errno(switch (e) {
        arch.vm.Error.NotHost => .bad_state,
        arch.vm.Error.NoVms, arch.vm.Error.OutOfFrames => .no_space,
    });
    const va = domain.mapFrames(d, m.ram_pa, pages, .data) catch {
        arch.vm.destroy(m);
        return errno(.no_space);
    };
    const vh = d.captable.?.insert(.vm, arch.vm.indexOf(m)) orelse {
        arch.vm.destroy(m);
        return errno(.no_space);
    };
    frame.set(1, @bitCast(vh));
    frame.set(2, va);
    return errno(.ok);
}

fn lookupVm(d: *domain.Domain, handle_bits: u64) ?*arch.vm.Vm {
    const h: shared.Handle = @bitCast(handle_bits);
    const idx = d.captable.?.lookup(h, .vm) orelse return null;
    const m = arch.vm.byIndex(idx) orelse return null;
    if (m.owner != @as(*anyopaque, @ptrCast(d))) return null;
    return m;
}

fn sysVmRun(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const m = lookupVm(d, frame.arg(0)) orelse return errno(.bad_handle);
    if (frame.arg(1) >= m.nvcpus) return errno(.bad_arg);
    const exit = arch.vm.run(m, frame.arg(1), frame.arg(2));
    frame.set(1, @intFromEnum(exit.kind));
    frame.set(2, exit.a);
    frame.set(3, exit.b);
    frame.set(4, exit.c);
    frame.set(5, exit.d);
    return errno(.ok);
}

fn sysVmAttachDevice(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const m = lookupVm(d, frame.arg(0)) orelse return errno(.bad_handle);
    const dh: shared.Handle = @bitCast(frame.arg(1));
    const idx = d.captable.?.lookup(dh, .device) orelse return errno(.bad_handle);
    const bar_ipa = frame.arg(2);
    if (bar_ipa % 4096 != 0 or frame.arg(3) < 32 or frame.arg(3) >= 96) return errno(.bad_arg);
    arch.vm.attachDevice(m, idx, bar_ipa, @intCast(frame.arg(3))) catch return errno(.no_space);
    return errno(.ok);
}

fn sysVmCpuOn(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const m = lookupVm(d, frame.arg(0)) orelse return errno(.bad_handle);
    arch.vm.vcpuOn(m, frame.arg(1), frame.arg(2), frame.arg(3)) catch |e| return errno(switch (e) {
        arch.vm.CpuOnError.NoSuchVcpu => .bad_arg,
        arch.vm.CpuOnError.AlreadyOn => .busy,
    });
    return errno(.ok);
}

fn sysVmSet(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const m = lookupVm(d, frame.arg(0)) orelse return errno(.bad_handle);
    arch.vm.setEntry(m, frame.arg(5), frame.arg(1), frame.arg(2), .{ frame.arg(3), frame.arg(4) });
    return errno(.ok);
}

fn sysWindowMap(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    const idx = d.captable.?.lookup(h, .window) orelse return errno(.bad_handle);
    if (idx >= pci.windows.len) return errno(.bad_handle);
    const w = pci.windows[idx];
    const off = frame.arg(1);
    const pages = frame.arg(2);
    if (pages != 0) {
        if (pages > 4096 or (off + pages) * 4096 > w.size) return errno(.bad_arg);
        const va = domain.mapMmio(d, w.base + off * 4096, pages) catch return errno(.no_space);
        frame.set(1, va);
    } else {
        frame.set(1, 0);
    }
    frame.set(2, w.base);
    frame.set(3, w.size);
    return errno(.ok);
}

fn sysDeviceRegister(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    const widx = d.captable.?.lookup(h, .window) orelse return errno(.bad_handle);
    if (widx != 0) return errno(.denied); // the ECAM holder registers
    // DeviceKind is sparse (gpu=16, input=18), so validate membership,
    // never @enumFromInt over a numeric range — an unhandled virtio type
    // would otherwise be illegal behaviour.
    const kind = std.enums.fromInt(shared.DeviceKind, frame.arg(2)) orelse return errno(.bad_arg);
    const pin: u8 = @truncate(frame.arg(5) & 0xff);
    const bar_index: u8 = @truncate((frame.arg(5) >> 8) & 0xff);
    const want_msi = (frame.arg(5) >> 16) & 1 != 0;
    const reg = pci.register(@intCast(frame.arg(1) & 0xffff), kind, bar_index, frame.arg(3), frame.arg(4), pin, want_msi) catch |e| return errno(switch (e) {
        pci.Error.TableFull => .no_space,
        else => .bad_arg,
    });
    const dh = d.captable.?.insert(.device, reg.idx) orelse return errno(.no_space);
    frame.set(1, @bitCast(dh));
    frame.set(2, reg.lpi);
    frame.set(3, if (reg.lpi != 0) arch.msi.translater() else 0);
    frame.set(4, if (reg.lpi != 0) arch.msi.data(reg.lpi) else 0);
    return errno(.ok);
}

fn sysPlatformRegister(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    _ = d.captable.?.lookup(h, .platform) orelse return errno(.bad_handle);
    if (!@hasDecl(arch.platform, "platformDeviceAllowed")) return errno(.bad_state);
    const kind = std.enums.fromInt(shared.DeviceKind, frame.arg(1)) orelse return errno(.bad_arg);
    // The platform's kinds only: a virtio kind is a PCI function's.
    switch (kind) {
        .uart, .hwrng, .gem, .pcie_brcm, .rp1_clocks, .rp1_gpio, .thermal, .rp1_pwm, .vc_mailbox, .sdhci, .soc_reset, .pcie_ext, .nvme, .mip, .rp1_irqcfg, .rp1_msix, .soc_gpio, .soc_pinctrl, .soc_pinctrl_d0, .sdio, .xhci, .framebuffer, .hvs, .pixelvalve => {},
        else => return errno(.bad_arg),
    }
    const pa = frame.arg(2);
    const len = frame.arg(3);
    // The line, and whether it carries pulses (a message interrupt
    // made a line): the controller is told before anything binds it.
    const edge = frame.arg(4) & shared.platform_intid_edge != 0;
    const intid = frame.arg(4) & ~shared.platform_intid_edge;
    if (intid > 0xffff or !arch.platform.platformDeviceAllowed(pa, len, @intCast(intid))) return errno(.denied);
    const idx = pci.registerPlatform(kind, pa, len, @intCast(intid), frame.arg(5)) catch return errno(.no_space);
    if (edge and intid != 0) arch.intc.configureEdge(@intCast(intid));
    const dh = d.captable.?.insert(.device, idx) orelse return errno(.no_space);
    frame.set(1, @bitCast(dh));
    return errno(.ok);
}

fn sysDevicetreeMap(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    _ = d.captable.?.lookup(h, .platform) orelse return errno(.bad_handle);
    if (!@hasDecl(arch.platform, "devicetree")) return errno(.bad_state);
    const blob = arch.platform.devicetree();
    if (blob.size == 0) return errno(.bad_state);
    const va = domain.mapReadOnly(d, blob.base, blob.size) catch return errno(.no_space);
    frame.set(1, va);
    frame.set(2, blob.size);
    return errno(.ok);
}

fn sysDmaWindow(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    const idx = d.captable.?.lookup(h, .device) orelse return errno(.bad_handle);
    if (!@hasDecl(arch.platform, "platformPoolWindow")) return errno(.bad_state);
    const w = arch.platform.platformPoolWindow(pci.devices[idx].bar_pa) orelse return errno(.bad_state);
    frame.set(1, w.cpu);
    frame.set(2, w.size);
    frame.set(3, w.bus);
    return errno(.ok);
}

/// What firmware passed at boot, kept by main as it found it.
pub var boot_args_buf: [512]u8 = undefined;
pub var boot_args_len: usize = 0;

fn sysBootArgs(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    _ = d.captable.?.lookup(h, .platform) orelse return errno(.bad_handle);
    const ptr = frame.arg(1);
    const len = @min(frame.arg(2), boot_args_len);
    domain.uaccessEnter(d);
    defer domain.uaccessLeave(d);
    if (!userRangeWritable(d, ptr, len)) return errno(.fault);
    arch.uaccess.copyToUser(ptr, boot_args_buf[0..len]);
    frame.set(1, len);
    return errno(.ok);
}

/// The console UART's device capability, or null: the one platform
/// device of kind `uart`.
fn consoleUart(d: *domain.Domain, handle_bits: u64) ?usize {
    const h: shared.Handle = @bitCast(handle_bits);
    const idx = d.captable.?.lookup(h, .device) orelse return null;
    return if (pci.devices[idx].kind == .uart) idx else null;
}

fn sysConsoleClaim(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const idx = consoleUart(d, frame.arg(0)) orelse return errno(.bad_handle);
    // The console's own UART, not merely a device someone called one.
    if (!@hasDecl(arch.console, "page") or pci.devices[idx].bar_pa != arch.console.page()) return errno(.bad_handle);
    const from = log.claim(@ptrCast(d), pci.devices[idx].intid) orelse return errno(.busy);
    frame.set(1, from);
    return errno(.ok);
}

fn sysConsoleRead(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    _ = consoleUart(d, frame.arg(0)) orelse return errno(.bad_handle);
    const from = frame.arg(1);
    const ptr = frame.arg(2);
    const len = frame.arg(3);
    if (len == 0 or len > log_read_max) return errno(.bad_arg);
    domain.uaccessEnter(d);
    defer domain.uaccessLeave(d);
    if (!userRangeWritable(d, ptr, len)) return errno(.fault);
    var tmp: [log_read_max]u8 = undefined;
    const r = log.consoleRead(@ptrCast(d), from, tmp[0..len]) orelse return errno(.denied);
    arch.uaccess.copyToUser(ptr, tmp[0..r.n]);
    frame.set(1, r.n);
    frame.set(2, r.start);
    frame.set(3, r.head);
    return errno(.ok);
}

fn sysDeviceInfo(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    const idx = d.captable.?.lookup(h, .device) orelse return errno(.bad_handle);
    const dev = &pci.devices[idx];
    frame.set(1, @intFromEnum(dev.kind));
    frame.set(2, dev.sid);
    frame.set(3, dev.bar_len);
    frame.set(4, dev.ident);
    return errno(.ok);
}

fn resolveIrq(d: *domain.Domain, handle_bits: u64, offset: u64) ?u32 {
    const h: shared.Handle = @bitCast(handle_bits);
    const idx = d.captable.?.lookup(h, .device) orelse return null;
    if (offset != 0) return null;
    const intid = pci.devices[idx].intid;
    return if (intid == 0) null else intid;
}

fn sysIrqBind(d: *domain.Domain, handle_bits: u64, notif_bits: u64, offset: u64) u64 {
    const intid = resolveIrq(d, handle_bits, offset) orelse return errno(.bad_handle);
    const nh: shared.Handle = @bitCast(notif_bits);
    const nobj = d.captable.?.lookup(nh, .notification) orelse return errno(.bad_handle);
    irq.bind(intid, @ptrFromInt(nobj)) catch |e| return errno(switch (e) {
        irq.Error.Busy => .busy,
        irq.Error.OutOfRange => .bad_arg,
    });
    return errno(.ok);
}

fn sysIrqAck(d: *domain.Domain, handle_bits: u64, offset: u64) u64 {
    const intid = resolveIrq(d, handle_bits, offset) orelse return errno(.bad_handle);
    irq.ack(intid) catch return errno(.bad_arg);
    return errno(.ok);
}

fn sysDmaAlloc(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const npages = frame.arg(0);
    // Up to 64 contiguous pages per call. The compositor's framebuffer (a
    // 1280x1024 scanout = 1280 pages) is a scatter-gather list of these, and
    // a per-domain address space holds only `max_mappings` windows, so bigger
    // chunks mean fewer of them — 20 chunks, not 80, well under the cap.
    if (npages == 0 or npages > 64) return errno(.bad_arg);
    const r = domain.mapDma(d, npages) catch return errno(.no_space);
    frame.set(1, r.va);
    frame.set(2, r.dev);
    return errno(.ok);
}

/// dma_shm(device, pages): a buffer for that device to read or write by
/// physical address, as a shared buffer its driver can hand on (the Pi's
/// display controller scans out of buffers the compositor draws in). The
/// device capability is the authority, and only a device the platform
/// describes whose DMA nothing translates or confines qualifies: a PCI
/// function's DMA is bound to its holder's address space (the IOMMU),
/// and a device behind a translator the kernel programs page by page or
/// behind a kept block gets its memory there (`dma_alloc`). What such a
/// device may reach is then the driver's word (what it writes into the
/// device's registers); this call does not make that true, it only
/// gives the driver memory that is fit to name. Contiguous, uncached,
/// charged to the shared buffers' account. x1 = the shm handle, x2 = the
/// address the device uses (physical: nothing is in between).
fn sysDmaShm(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    const idx = d.captable.?.lookup(h, .device) orelse return errno(.bad_handle);
    const npages = frame.arg(1);
    if (npages == 0 or npages > ipc.shm_max_pages) return errno(.bad_arg);
    const dev = &pci.devices[idx];
    if (dev.cfg_pa != 0 or pci.canDma(idx)) return errno(.bad_state);
    if (@hasDecl(arch.platform, "platformDmaCovers") and arch.platform.platformDmaCovers(dev.bar_pa)) return errno(.bad_state);
    if (@hasDecl(arch.platform, "platformPoolCovers") and arch.platform.platformPoolCovers(dev.bar_pa)) return errno(.bad_state);
    const got = ipc.createDmaShm(@intCast(npages), d.name) orelse return errno(.no_space);
    // A device whose driver has asked for its DMA to be confined (the
    // Pi's display controller, `dma_confine`): the buffer is granted on
    // its IOMMU before anyone has it, or it is not had at all.
    if (@hasDecl(arch.platform, "platformShmGranted") and arch.platform.platformShmGranted(dev.bar_pa)) {
        if (!arch.platform.platformShmGrant(dev.bar_pa, @intFromPtr(got.shm), .{ .name = d.name, .id = d.id }, got.pa, npages)) {
            ipc.unrefShm(got.shm);
            return errno(.no_space);
        }
        got.shm.dma_granted = true;
    }
    const sh = d.captable.?.insert(.shm, @intFromPtr(got.shm)) orelse {
        ipc.unrefShm(got.shm);
        return errno(.no_space);
    };
    frame.set(1, @bitCast(sh));
    frame.set(2, got.pa);
    return errno(.ok);
}

/// dma_confine(device_handle, framebuffer_handle, on): switch on the
/// IOMMU in front of a platform device whose driver asks for it (the
/// Pi 5's display controller), with the firmware's frame buffer — the
/// `framebuffer` device's range, which the firmware's display list
/// scans out — granted for the rest of the boot first; from then on
/// its `dma_shm` buffers are granted, and nothing else is reachable by
/// it. `on` 0 switches it back off, as found (the framebuffer handle
/// is then not looked at). Both capabilities are the authority: the
/// device's, to decide what it may read; the frame buffer's, to name
/// that memory. x1 = the control register after, x2 = 1 when it was
/// already so. bad_state: no such IOMMU in front of this device, an
/// IOMMU this kernel does not know, or the frame buffer out of its
/// reach; no_space: no memory for the table. Every step is in the
/// kernel's log.
fn sysDmaConfine(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    const idx = d.captable.?.lookup(h, .device) orelse return errno(.bad_handle);
    if (!@hasDecl(arch.platform, "platformDmaConfine")) return errno(.bad_state);
    const dev = &pci.devices[idx];
    if (dev.cfg_pa != 0) return errno(.bad_state);
    const want = frame.arg(2) != 0;
    var fb_pa: u64 = 0;
    var fb_len: u64 = 0;
    if (want) {
        const fh: shared.Handle = @bitCast(frame.arg(1));
        const fidx = d.captable.?.lookup(fh, .device) orelse return errno(.bad_handle);
        const fb = &pci.devices[fidx];
        if (fb.kind != .framebuffer) return errno(.bad_handle);
        fb_pa = fb.bar_pa;
        fb_len = fb.bar_len;
    }
    const r = arch.platform.platformDmaConfine(dev.bar_pa, fb_pa, fb_len, want) catch |e| return errno(switch (e) {
        error.NoMemory => .no_space,
        else => .bad_state,
    });
    frame.set(1, r.ctrl);
    frame.set(2, @intFromBool(r.already));
    return errno(.ok);
}

/// dma_refused(device_handle) -> x1 = the DMA refusals of the device's
/// IOMMU since boot (looked for now), x2 = the last one's address, x3 =
/// 1 while it translates. The device's capability is the authority to
/// ask; bad_state for a device with no such IOMMU.
fn sysDmaRefused(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    const idx = d.captable.?.lookup(h, .device) orelse return errno(.bad_handle);
    if (!@hasDecl(arch.platform, "platformDmaRefused")) return errno(.bad_state);
    const r = arch.platform.platformDmaRefused(pci.devices[idx].bar_pa) orelse return errno(.bad_state);
    frame.set(1, r.count);
    frame.set(2, r.last);
    frame.set(3, @intFromBool(r.on));
    return errno(.ok);
}

// ------------------------------------------------------- domain management

/// spawn(spawner, image, arg, chan, flags, limits): create a child domain
/// from an embedded image with exactly the named grants; returns a
/// domain_ctl handle. The child's budgets (x5: kobj KB in the low word,
/// user KB in the high word; 0 = defaults) are a slice of the caller's —
/// accounts cascade, so the caller's limits bound the whole subtree. The
/// caller's registered death-watch (if any) is signaled when the child
/// dies, and destroying the caller destroys the child.
fn sysSpawn(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const spawner_h: shared.Handle = @bitCast(frame.arg(0));
    _ = d.captable.?.lookup(spawner_h, .spawner) orelse return errno(.bad_handle);
    // The image is whatever the caller staged in its shm buffer: the
    // kernel has no table and no paths, only a copy. The caller's cap
    // keeps the buffer alive across the (synchronous) copy.
    const image_h: shared.Handle = @bitCast(frame.arg(1));
    const image_obj = d.captable.?.lookup(image_h, .shm) orelse return errno(.bad_handle);
    const image: domain.ImageSource = .{ .shm = @ptrFromInt(image_obj) };
    const flags = frame.arg(4);

    const limits = frame.arg(5);
    var manifest: domain.Manifest = .{
        .grant_debug_log = flags & shared.SpawnFlags.grant_log != 0,
        .grant_spawner = flags & shared.SpawnFlags.grant_spawner != 0,
        .arg = frame.arg(2),
        .auto_reap = true,
        .watcher = d.death_watch,
        .parent = d,
    };
    if (flags & shared.SpawnFlags.grant_bootfs != 0) manifest.grant_bootfs = true;
    if (flags & shared.SpawnFlags.grant_introspect != 0) manifest.grant_introspect = true;
    if (flags & shared.SpawnFlags.grant_clock != 0) manifest.grant_clock = true;
    // The hypervisor is the spawner's to pass on only if it holds it: a
    // domain without the cap cannot mint one for a child.
    if (flags & shared.SpawnFlags.grant_hypervisor != 0) manifest.grant_hypervisor = d.captable.?.holds(.hypervisor);
    if (limits & 0xffff_ffff != 0) manifest.kobj_limit = (limits & 0xffff_ffff) << 10;
    if (limits >> 32 != 0) manifest.user_limit = (limits >> 32) << 10;
    manifest.cpu_permille = frame.arg(6) & 0xffff;
    manifest.cores = (frame.arg(6) >> 16) & 0xff;
    if (frame.arg(3) != 0) {
        const chan_h: shared.Handle = @bitCast(frame.arg(3));
        if (flags & shared.SpawnFlags.chan_side_a != 0) {
            const obj = d.captable.?.lookup(chan_h, .channel_a) orelse return errno(.bad_handle);
            const ch: *ipc.Channel = @ptrFromInt(obj);
            ipc.refSide(ch, .a, 0);
            manifest.grant_channel_a = ch;
        } else {
            // The badge on the caller's cap travels with it: a host that
            // minted a scoped end for the child hears the child under it,
            // and the child's death as that badge's `client_dead`.
            const found = d.captable.?.lookupBadge(chan_h, .channel_b) orelse return errno(.bad_handle);
            const ch: *ipc.Channel = @ptrFromInt(found.obj);
            ipc.refSide(ch, .b, found.badge);
            manifest.grant_channel_b = ch;
            manifest.grant_channel_b_badge = found.badge;
        }
    }

    const child = domain.spawn(null, image, manifest) catch |e| {
        if (manifest.grant_channel_a) |ch| ipc.unrefSide(ch, .a, 0);
        if (manifest.grant_channel_b) |ch| ipc.unrefSide(ch, .b, manifest.grant_channel_b_badge);
        // The caller sees one of three errnos; the log keeps the cause.
        log.info("spawn by {s} refused: {t}", .{ d.name, e });
        if (e == domain.Error.QuotaExceeded) {
            // The child's own limits first: a refusal with every parent
            // far from its limit is the child's budget too small for its
            // image and stack (the web drill's script unit, 2026-09-18).
            log.info("  child asked for: user {d} KB, kobj {d} KB", .{ manifest.user_limit / 1024, manifest.kobj_limit / 1024 });
            logAccountChain(d);
        }
        return errno(switch (e) {
            domain.Error.QuotaExceeded => .no_space,
            domain.Error.BadImage => .bad_arg,
            domain.Error.CoresBusy => .busy,
            // A child refused because its parent is being revoked is a
            // death, not a budget: a session manager must not read a
            // logout race as "out of memory".
            domain.Error.ParentDying => .peer_dead,
            else => .no_space,
        });
    };
    child.ctl_governed = true;
    _ = child.ctl_refs.fetchAdd(1, .acq_rel);
    const h = d.captable.?.insert(.domain_ctl, @intFromPtr(child)) orelse {
        _ = child.ctl_refs.fetchSub(1, .acq_rel);
        domain.destroy(child);
        return errno(.no_space);
    };
    frame.set(1, @bitCast(h));
    return errno(.ok);
}

/// Dump the account chain from `d` up, so it is clear WHICH limit
/// (memory vs kobj) at WHICH domain in the parent chain is the binding
/// one: a refused spawn's and a refused commit's line.
fn logAccountChain(d: *domain.Domain) void {
    var a: ?*domain.Domain = d;
    while (a) |dd| : (a = dd.parent) {
        log.info("  quota {s}: user {d}/{d} KB, kobj {d}/{d} KB", .{
            dd.name,
            dd.user_mem.used.load(.monotonic) / 1024,
            dd.user_mem.limit / 1024,
            dd.kobj.used.load(.monotonic) / 1024,
            dd.kobj.limit / 1024,
        });
    }
}

// ---------------------------------------------------------------- memory

/// mem_commit(va, len): see shared.Syscall.mem_commit. The caller's own
/// range, charged to its own account chain: no capability names it,
/// because nothing here is anyone else's (DESIGN, "Committed memory").
fn sysMemCommit(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const va = frame.arg(0);
    const len = frame.arg(1);
    const n = domain.commit(d, va, len) catch |e| {
        if (e == domain.MemError.BadRange) return errno(.bad_arg);
        const why: u64 = switch (e) {
            domain.MemError.QuotaExceeded => 1,
            domain.MemError.OutOfFrames => 2,
            else => 3,
        };
        log.info("commit by {s} refused: {t} ({d} KB at 0x{x})", .{ d.name, e, len / 1024, va });
        if (why == 2) {
            const st = pmem.stats();
            log.info("  pmem: {d} KB free, {d} KB of them promised", .{ st.free_bytes / 1024, st.promised_bytes / 1024 });
        } else logAccountChain(d);
        frame.set(1, why);
        return errno(.no_space);
    };
    frame.set(1, n);
    return errno(.ok);
}

/// mem_decommit(va, len): see shared.Syscall.mem_decommit.
fn sysMemDecommit(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const n = domain.decommit(d, frame.arg(0), frame.arg(1)) catch |e| return errno(switch (e) {
        domain.MemError.BadRange => .bad_arg,
        domain.MemError.DeviceBound => .bad_state,
        else => .no_space,
    });
    frame.set(1, n);
    return errno(.ok);
}

fn sysChanCreate(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const ch = ipc.createChannel(1, 1) catch return errno(.no_space);
    const ha = d.captable.?.insert(.channel_a, @intFromPtr(ch)) orelse {
        ipc.unrefSide(ch, .a, 0);
        ipc.unrefSide(ch, .b, 0);
        return errno(.no_space);
    };
    const hb = d.captable.?.insert(.channel_b, @intFromPtr(ch)) orelse {
        _ = d.captable.?.remove(ha);
        ipc.unrefSide(ch, .a, 0);
        ipc.unrefSide(ch, .b, 0);
        return errno(.no_space);
    };
    frame.set(1, @bitCast(ha));
    frame.set(2, @bitCast(hb));
    return errno(.ok);
}

fn sysDomainStat(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    const obj = d.captable.?.lookup(h, .domain_ctl) orelse return errno(.bad_handle);
    const child: *domain.Domain = @ptrFromInt(obj);
    trace.record(.domain_stat, child.id, @intFromEnum(child.state));
    const state: u64 = switch (child.state) {
        .alive => @intFromEnum(shared.DomainState.alive),
        .dying => @intFromEnum(shared.DomainState.dying),
        else => @intFromEnum(shared.DomainState.dead),
    };
    // Two views, chosen by x1. The default: the state, the exit code,
    // then the memory budgets as used KB << 32 | limit KB (introspection
    // for supervisors). The resource view (x1 = 1): the state with the
    // live thread count in bits 8..15, the domain's lifetime CPU spend
    // in cycles (the caller turns two readings into a rate over its own
    // interval, the way top does — no dependence on the budget period),
    // then the same two memory words. A supervisor that shows what its
    // children cost (a task manager over init's unit table) reads this
    // without an introspect grant: the ctl cap it holds is the authority.
    if (frame.arg(1) == 1) {
        frame.set(1, state | (@as(u64, @min(child.threads_alive.load(.monotonic), 255)) << 8));
        frame.set(2, child.cpu.total.load(.monotonic));
    } else {
        frame.set(1, state);
        frame.set(2, child.exit_code);
    }
    frame.set(3, ((child.kobj.balance() / 1024) << 32) | (child.kobj.limit / 1024));
    frame.set(4, ((child.user_mem.balance() / 1024) << 32) | (child.user_mem.limit / 1024));
    return errno(.ok);
}

/// The introspection gate: a spawner cap (the right to create domains
/// carries the right to see the ledger) or a read-only introspect cap
/// (the ledger alone — what a `ps` tool holds).
fn introspectOk(d: *domain.Domain, handle_bits: u64) bool {
    const h: shared.Handle = @bitCast(handle_bits);
    if (d.captable.?.lookup(h, .spawner) != null) return true;
    return d.captable.?.lookup(h, .introspect) != null;
}

/// domain_list(cap, buf, len): typed DomainRec records for every live
/// domain — the whole tree.
fn sysDomainList(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    if (!introspectOk(d, frame.arg(0))) return errno(.bad_handle);
    const ptr = frame.arg(1);
    const len = frame.arg(2);
    if (len == 0 or len > 64 * 1024) return errno(.bad_arg);
    domain.uaccessEnter(d);
    defer domain.uaccessLeave(d);
    if (!userRangeWritable(d, ptr, len)) return errno(.fault);
    frame.set(1, arch.uaccess.withUserBuffer(ptr, len, {}, struct {
        fn f(_: void, buf: []u8) u64 {
            return domain.fillRecs(buf);
        }
    }.f));
    return errno(.ok);
}

/// log_read(cap, from, buf, len): the recent log from offset `from` —
/// see shared.Syscall.log_read. Gated like the ledger: reading what every
/// domain printed is introspection of the whole machine.
fn sysLogRead(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    if (!introspectOk(d, frame.arg(0))) return errno(.bad_handle);
    const from = frame.arg(1);
    const ptr = frame.arg(2);
    const len = frame.arg(3);
    if (len == 0 or len > log_read_max) return errno(.bad_arg);
    domain.uaccessEnter(d);
    defer domain.uaccessLeave(d);
    if (!userRangeWritable(d, ptr, len)) return errno(.fault);
    // Read into a kernel buffer under the log's lock, then out to the
    // caller: the ring is never copied through a user pointer.
    var tmp: [log_read_max]u8 = undefined;
    // The selector (arg 4): 0 the live log; 1 the previous boot's
    // records from the kept ring, `pos text` lines from position `from`;
    // 2 what the kept ring holds (`shared.keptring.Info`); 3 release the
    // previous boot's records (zeroed). Same authority as the live log.
    const r: log.Read = switch (frame.arg(4)) {
        0 => log.read(from, tmp[0..len]),
        1 => log.readPrev(from, tmp[0..len]),
        2 => blk: {
            const ki = log.keptInfo();
            const bytes = std.mem.asBytes(&ki);
            if (len < bytes.len) return errno(.bad_arg);
            @memcpy(tmp[0..bytes.len], bytes);
            break :blk .{ .n = bytes.len, .start = 0, .head = 0 };
        },
        3 => blk: {
            log.releasePrev();
            break :blk .{ .n = 0, .start = 0, .head = 0 };
        },
        else => return errno(.bad_arg),
    };
    arch.uaccess.copyToUser(ptr, tmp[0..r.n]);
    frame.set(1, r.n);
    frame.set(2, r.start);
    frame.set(3, r.head);
    return errno(.ok);
}
const log_read_max = 2048;

// ---------------------------------------------------------------- entropy

/// getrandom(buf, len): CSPRNG bytes straight into the caller's buffer.
/// No capability: randomness is not authority over anything (it has the
/// same standing as the counter). Fail-closed before the first seed.
fn sysGetrandom(d: *domain.Domain, ptr: u64, len: u64) u64 {
    if (len == 0 or len > shared.rng_max_request) return errno(.bad_arg);
    domain.uaccessEnter(d);
    defer domain.uaccessLeave(d);
    if (!userRangeWritable(d, ptr, len)) return errno(.fault);
    // Drawn into a kernel buffer, then copied out: the pool never writes
    // through a user pointer itself.
    var tmp: [shared.rng_max_request]u8 = undefined;
    rng.fill(tmp[0..len]) catch return errno(.bad_state);
    arch.uaccess.copyToUser(ptr, tmp[0..len]);
    @memset(tmp[0..len], 0);
    return errno(.ok);
}

/// rng_seed(entropy, buf, len): the entropy cap — held by the rng driver
/// — is the only way bytes enter the pool.
fn sysRngSeed(d: *domain.Domain, handle_bits: u64, ptr: u64, len: u64) u64 {
    const h: shared.Handle = @bitCast(handle_bits);
    _ = d.captable.?.lookup(h, .entropy) orelse return errno(.bad_handle);
    if (len < shared.rng_min_seed or len > shared.rng_max_request) return errno(.bad_arg);
    domain.uaccessEnter(d);
    defer domain.uaccessLeave(d);
    if (!userRangeOk(d, ptr, len)) return errno(.fault);
    var tmp: [shared.rng_max_request]u8 = undefined;
    arch.uaccess.copyFromUser(tmp[0..len], ptr);
    rng.seed(tmp[0..len]);
    @memset(tmp[0..len], 0);
    return errno(.ok);
}

/// sysinfo(cap): pmem free bytes (less those promised: what can still be
/// had), total bytes, online cores, uptime ticks.
/// With a buffer (x1 = ptr, x2 = len), the fuller record shared.SysStats
/// describes — those four, the cycle counter and its rate, then each
/// core's busy cycles — written as u64 words; x1 = the word count.
fn sysSysinfo(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    if (!introspectOk(d, frame.arg(0))) return errno(.bad_handle);
    const st = pmem.stats();
    const cores = sched.onlineCount();
    const free = st.free_bytes - st.promised_bytes;
    if (frame.arg(1) == 0) {
        frame.set(1, free);
        frame.set(2, st.total_bytes);
        frame.set(3, cores);
        frame.set(4, sched.uptimeTicks());
        return errno(.ok);
    }
    const ptr = frame.arg(1);
    const len = frame.arg(2);
    const words = shared.SysStats.head_words + cores;
    if (len < words * 8 or len > 4096) return errno(.bad_arg);
    domain.uaccessEnter(d);
    defer domain.uaccessLeave(d);
    if (!userRangeWritable(d, ptr, len)) return errno(.fault);
    const Ctx = struct { free: u64, total: u64, promised: u64, cores: u64 };
    frame.set(1, arch.uaccess.withUserBuffer(ptr, len, Ctx{ .free = free, .total = st.total_bytes, .promised = st.promised_bytes, .cores = cores }, struct {
        fn f(c: Ctx, buf: []u8) u64 {
            const put = struct {
                fn w(b: []u8, i: usize, v: u64) void {
                    std.mem.writeInt(u64, b[i * 8 ..][0..8], v, .little);
                }
            }.w;
            put(buf, shared.SysStats.free_bytes, c.free);
            put(buf, shared.SysStats.total_bytes, c.total);
            put(buf, shared.SysStats.cores, c.cores);
            put(buf, shared.SysStats.uptime_ticks, sched.uptimeTicks());
            put(buf, shared.SysStats.now_cycles, arch.cpu.cycles());
            put(buf, shared.SysStats.cycle_hz, arch.cpu.cycleHz());
            put(buf, shared.SysStats.promised_bytes, c.promised);
            var i: usize = 0;
            while (i < c.cores) : (i += 1) put(buf, shared.SysStats.head_words + i, sched.busyCycles(i));
            return shared.SysStats.head_words + c.cores;
        }
    }.f));
    return errno(.ok);
}

/// clock_set: the time service's authority to say what time it is.
fn sysClockSet(d: *domain.Domain, handle_bits: u64, boot_epoch_ms: u64) u64 {
    const h: shared.Handle = @bitCast(handle_bits);
    _ = d.captable.?.lookup(h, .clock) orelse return errno(.bad_handle);
    clock.set(boot_epoch_ms);
    return errno(.ok);
}

fn sysDomainDestroy(d: *domain.Domain, handle_bits: u64) u64 {
    const h: shared.Handle = @bitCast(handle_bits);
    const obj = d.captable.?.lookup(h, .domain_ctl) orelse return errno(.bad_handle);
    domain.destroy(@ptrFromInt(obj));
    return errno(.ok);
}

fn sysWatchDeaths(d: *domain.Domain, handle_bits: u64) u64 {
    const h: shared.Handle = @bitCast(handle_bits);
    const obj = d.captable.?.lookup(h, .notification) orelse return errno(.bad_handle);
    const n: *ipc.Notification = @ptrFromInt(obj);
    d.death_watch = n;
    ipc.bindNotification(n, sched.thisCpu().current);
    return errno(.ok);
}

fn sysCapDrop(d: *domain.Domain, handle_bits: u64) u64 {
    const h: shared.Handle = @bitCast(handle_bits);
    if (h.slot >= cap.slots) return errno(.bad_handle);
    const e = &d.captable.?.entries[h.slot];
    if (e.generation != h.generation or e.cap_type == .empty) return errno(.bad_handle);
    const ct = e.cap_type;
    const obj = e.object;
    const badge = e.badge;
    _ = d.captable.?.remove(h);
    if (ct == .device) arch.iommu.detachIfHolder(obj, @ptrCast(d), d.asid);
    ipc.releaseCap(ct, obj, badge);
    return errno(.ok);
}

// --------------------------------------------------------------- channels

fn sysCall(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const handle: shared.Handle = @bitCast(frame.arg(0));
    const lb = d.captable.?.lookupBadge(handle, .channel_b) orelse return errno(.bad_handle);
    const ch: *ipc.Channel = @ptrFromInt(lb.obj);
    // A domain calling a channel it serves would wait for itself: the
    // only thread that could answer is the one about to block. Refused
    // here so a service handed one of its own endpoints by a client gets
    // an error, not a hang (the document broker met exactly this).
    if (ipc.servedBy(ch, @ptrCast(d))) return errno(.self_call);

    var msg: ipc.Msg = .{ .data = frame.msgWords() };
    if (frame.arg(5) != 0) {
        if (attachCap(d, frame.arg(5), &msg)) |e| return errno(e);
    }
    const res = ipc.call(ch, msg, lb.badge);
    if (res.err != .ok) {
        dropAttachment(res.msg);
        return errno(res.err);
    }
    deliver(d, res.msg, frame);
    return errno(.ok);
}

fn sysRecv(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const handle: shared.Handle = @bitCast(frame.arg(0));
    const obj = d.captable.?.lookup(handle, .channel_a) orelse return errno(.bad_handle);
    const ch: *ipc.Channel = @ptrFromInt(obj);
    var msg: ipc.Msg = .{};
    var badge: u64 = 0;
    var token: u64 = 0;
    ipc.noteServer(ch, @ptrCast(d));
    const e = ipc.recv(ch, &msg, &badge, &token);
    frame.set(6, badge); // client_dead names the dead identity here too
    if (e != .ok) return errno(e);
    deliver(d, msg, frame);
    frame.set(7, token);
    return errno(.ok);
}

/// chan_mint(chan_a, badge) -> badged channel_b handle. Only the serving
/// side can mint identities for its own channel; the identity is
/// refcounted on its own so recv reports client_dead when its last cap
/// dies (no_space when the badge table is full).
fn sysChanMint(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const handle: shared.Handle = @bitCast(frame.arg(0));
    const obj = d.captable.?.lookup(handle, .channel_a) orelse return errno(.bad_handle);
    const ch: *ipc.Channel = @ptrFromInt(obj);
    ipc.mintBadge(ch, frame.arg(1)) catch return errno(.no_space);
    const h = d.captable.?.insertBadged(.channel_b, obj, frame.arg(1)) orelse {
        ipc.unrefSide(ch, .b, frame.arg(1));
        return errno(.no_space);
    };
    frame.set(2, @bitCast(h));
    return errno(.ok);
}

/// chan_same(a, b): do two channel caps name one channel? Either side,
/// any badge; the object identity is all that is compared.
fn sysChanSame(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const a = channelOf(d, frame.arg(0)) orelse return errno(.bad_handle);
    const b = channelOf(d, frame.arg(1)) orelse return errno(.bad_handle);
    frame.set(1, @intFromBool(a == b));
    return errno(.ok);
}

/// cap_kind(handle): what the caller's capability is, as shared.CapKind.
fn sysCapKind(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const h: shared.Handle = @bitCast(frame.arg(0));
    const t = d.captable.?.kindOf(h) orelse return errno(.bad_handle);
    const kind: shared.CapKind = switch (t) {
        .empty => .none,
        .debug_log => .debug_log,
        .channel_a => .channel_a,
        .channel_b => .channel_b,
        .notification => .notification,
        .shm => .shm,
        .spawner => .spawner,
        .domain_ctl => .domain_ctl,
        .window => .window,
        .device => .device,
        .entropy => .entropy,
        .introspect => .introspect,
        .hypervisor => .hypervisor,
        .clock => .clock,
        .vm => .vm,
        .platform => .platform,
    };
    frame.set(1, @intFromEnum(kind));
    return errno(.ok);
}

fn channelOf(d: *domain.Domain, handle_bits: u64) ?u64 {
    const handle: shared.Handle = @bitCast(handle_bits);
    if (d.captable.?.lookup(handle, .channel_a)) |obj| return obj;
    if (d.captable.?.lookupBadge(handle, .channel_b)) |lb| return lb.obj;
    return null;
}

fn sysReply(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const handle: shared.Handle = @bitCast(frame.arg(0));
    const obj = d.captable.?.lookup(handle, .channel_a) orelse return errno(.bad_handle);
    const ch: *ipc.Channel = @ptrFromInt(obj);
    var msg: ipc.Msg = .{ .data = frame.msgWords() };
    if (frame.arg(5) != 0) {
        if (attachCap(d, frame.arg(5), &msg)) |e| return errno(e);
    }
    // x6: the reply token from recv (0 = the oldest pending caller).
    const e = ipc.replyTo(ch, msg, frame.arg(6));
    if (e != .ok) dropAttachment(msg);
    return errno(e);
}

/// Resolve a handle the sender wants to attach; the object gains a ref that
/// the receiver's new cap (or a failed delivery) later releases. Refcounted
/// objects (shm, notifications, channel ends) travel with a ref; authority
/// caps (log, spawner, devices, entropy, introspection) are plain words the
/// receiver simply gains — delegation is copying, as with any capability.
fn attachCap(d: *domain.Domain, handle_bits: u64, msg: *ipc.Msg) ?shared.Errno {
    const handle: shared.Handle = @bitCast(handle_bits);
    if (handle.slot < cap.slots) {
        const e = &d.captable.?.entries[handle.slot];
        if (e.generation == handle.generation) switch (e.cap_type) {
            .debug_log, .spawner, .device, .entropy, .introspect, .hypervisor, .window, .clock, .platform => {
                msg.cap_type = @intFromEnum(e.cap_type);
                msg.cap_obj = e.object;
                return null;
            },
            else => {},
        };
    }
    if (d.captable.?.lookup(handle, .shm)) |obj| {
        ipc.refShm(@ptrFromInt(obj));
        msg.cap_type = @intFromEnum(cap.CapType.shm);
        msg.cap_obj = obj;
        return null;
    }
    if (d.captable.?.lookup(handle, .notification)) |obj| {
        ipc.refNotification(@ptrFromInt(obj));
        msg.cap_type = @intFromEnum(cap.CapType.notification);
        msg.cap_obj = obj;
        return null;
    }
    if (d.captable.?.lookupBadge(handle, .channel_b)) |lb| {
        ipc.refSide(@ptrFromInt(lb.obj), .b, lb.badge);
        msg.cap_type = @intFromEnum(cap.CapType.channel_b);
        msg.cap_obj = lb.obj;
        msg.cap_badge = lb.badge; // the badge travels with the cap
        return null;
    }
    if (d.captable.?.lookup(handle, .channel_a)) |obj| {
        ipc.refSide(@ptrFromInt(obj), .a, 0);
        msg.cap_type = @intFromEnum(cap.CapType.channel_a);
        msg.cap_obj = obj;
        return null;
    }
    return .denied;
}

/// Hand a received message to user registers, translating any attached cap
/// into the receiving domain's table.
fn deliver(d: *domain.Domain, msg: ipc.Msg, frame: *arch.trap.TrapFrame) void {
    frame.setMsgWords(msg.data);
    frame.set(5, 0);
    if (msg.cap_type != 0) {
        const ct: cap.CapType = @enumFromInt(msg.cap_type);
        if (d.captable.?.insertBadged(ct, msg.cap_obj, msg.cap_badge)) |h| {
            frame.set(5, @bitCast(h));
            // Receiving a device binds its DMA to this address space: the
            // last holder handed the cap is the one whose memory it sees.
            // (A platform device has no DMA to bind.)
            if (ct == .device and pci.canDma(msg.cap_obj)) {
                domain.ensureMsiDoorbell(d);
                // The device translates through this domain's tables, and a
                // DMA into a page never touched would be refused, not
                // filled: every committed .bss page is populated first,
                // and from here on none is decommitted (domain.bindDma).
                if (!domain.bindDma(d)) log.warn("domain {s}: its .bss could not be populated whole before its device attached; DMA into untouched pages will be refused", .{d.name});
                arch.iommu.attach(msg.cap_obj, d.user_root_pa, d.asid, @ptrCast(d));
            } else if (ct == .device and @hasDecl(arch.platform, "platformDmaCovers") and
                msg.cap_obj < pci.count and arch.platform.platformDmaCovers(pci.devices[msg.cap_obj].bar_pa))
            {
                // A device behind an IOMMU that takes grants page by page:
                // from here on this domain's DMA allocations are granted.
                d.platform_dma = true;
            } else if (ct == .device and @hasDecl(arch.platform, "platformPoolCovers") and
                msg.cap_obj < pci.count and arch.platform.platformPoolCovers(pci.devices[msg.cap_obj].bar_pa))
            {
                // A device on a link with no IOMMU, confined by the
                // bridge to a block of memory: this domain's DMA
                // allocations come from that block.
                d.dma_pool = true;
            }
        } else {
            dropAttachment(msg); // table full: the grant is dropped, not leaked
        }
    }
}

fn dropAttachment(msg: ipc.Msg) void {
    if (msg.cap_type != 0) {
        ipc.releaseCap(@enumFromInt(msg.cap_type), msg.cap_obj, msg.cap_badge);
    }
}

// ---------------------------------------------------- notifications & shm

/// timer_arm(notification, period_ticks, bits): a periodic signal on the
/// caller's notification (0 = disarm).
fn sysTimerArm(d: *domain.Domain, handle_bits: u64, period: u64, bits: u64) u64 {
    const handle: shared.Handle = @bitCast(handle_bits);
    const obj = d.captable.?.lookup(handle, .notification) orelse return errno(.bad_handle);
    if (period > 60 * 60 * timer.ticks_per_second) return errno(.bad_arg);
    if (!ipc.armTimer(@ptrFromInt(obj), period, bits, sched.uptimeTicks())) return errno(.no_space);
    return errno(.ok);
}

fn sysNotifyCreate(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const n = ipc.createNotification() catch return errno(.no_space);
    const h = d.captable.?.insert(.notification, @intFromPtr(n)) orelse {
        ipc.unrefNotification(n);
        return errno(.no_space);
    };
    frame.set(1, @bitCast(h));
    return errno(.ok);
}

fn sysNotifySignal(d: *domain.Domain, handle_bits: u64, bits: u64) u64 {
    const handle: shared.Handle = @bitCast(handle_bits);
    const obj = d.captable.?.lookup(handle, .notification) orelse return errno(.bad_handle);
    ipc.signal(@ptrFromInt(obj), bits);
    return errno(.ok);
}

fn sysNotifyWait(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const handle: shared.Handle = @bitCast(frame.arg(0));
    const obj = d.captable.?.lookup(handle, .notification) orelse return errno(.bad_handle);
    const res = ipc.wait(@ptrFromInt(obj));
    frame.set(1, res.bits);
    return errno(res.err);
}

fn sysShmCreate(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const npages = frame.arg(0);
    if (npages > ipc.shm_max_pages) {
        // Said, since the refusal surfaces far away: a window's taller
        // page buffer was refused here in silence and the page was
        // black (the Pi, 2026-12-18).
        log.info("shm: refused {d} pages for {s}: one buffer may be {d} pages at most", .{ npages, d.name, ipc.shm_max_pages });
        return errno(.bad_arg);
    }
    if (npages == 0) return errno(.bad_arg);
    const s = ipc.createShmBy(@intCast(npages), d.name) orelse return errno(.no_space);
    const h = d.captable.?.insert(.shm, @intFromPtr(s)) orelse {
        ipc.unrefShm(s);
        return errno(.no_space);
    };
    frame.set(1, @bitCast(h));
    return errno(.ok);
}

fn sysShmMap(d: *domain.Domain, frame: *arch.trap.TrapFrame) u64 {
    const handle: shared.Handle = @bitCast(frame.arg(0));
    const obj = d.captable.?.lookup(handle, .shm) orelse return errno(.bad_handle);
    const s: *ipc.Shm = @ptrFromInt(obj);
    const va = domain.mapShm(d, s) catch |e| {
        // Log the chain: "the Nth window silently won't open" has cost
        // days before. A domain has max_mappings windows; the compositor's
        // 1920x1200 framebuffer alone takes 36 of them.
        if (e == domain.Error.NoMapSlots) log.info("domain {s}#{d}: out of mapping windows ({d})", .{ d.name, d.id, domain.max_mappings });
        return errno(.no_space);
    };
    frame.set(1, va);
    frame.set(2, s.npages); // so services can bound IO by the real window
    return errno(.ok);
}

/// shm_unmap(va): the window at va goes and its ref on the buffer with
/// it — how a service lets go of a dead client's buffer.
fn sysShmUnmap(d: *domain.Domain, va: u64) u64 {
    domain.unmapShm(d, va) catch return errno(.bad_arg);
    return errno(.ok);
}

fn sysLog(d: *domain.Domain, handle_bits: u64, ptr: u64, len: u64) u64 {
    const handle: shared.Handle = @bitCast(handle_bits);
    _ = d.captable.?.lookup(handle, .debug_log) orelse return errno(.bad_handle);
    if (len == 0 or len > 256) return errno(.bad_arg);
    domain.uaccessEnter(d);
    defer domain.uaccessLeave(d);
    if (!userRangeOk(d, ptr, len)) return errno(.fault);
    if (build_options.pan_test) {
        // The drill: a range-checked, perfectly mapped user byte, touched
        // with the window closed. PAN must refuse it.
        log.info("pan-test: touching the caller's buffer outside a uaccess window", .{});
        _ = arch.uaccess.touchOutsideWindow(ptr);
        log.warn("pan-test: the access went through — no PAN on this CPU", .{});
    }
    var line: [256]u8 = undefined;
    arch.uaccess.copyFromUser(line[0..len], ptr);
    var st: [16]u8 = undefined;
    log.print("{s} [{s}] {s}\n", .{ log.stamp(&st), d.name, line[0..len] });
    return errno(.ok);
}

/// thread_create(entry, x0, x1, stack_top): the entry must lie in the
/// image and the stack top in writable user memory; the rest is the
/// domain's business.
fn sysThreadCreate(d: *domain.Domain, entry: u64, x0: u64, x1: u64, sp: u64) u64 {
    if (!userRangeOk(d, entry, 4) or entry % 4 != 0) return errno(.fault);
    if (sp % 16 != 0 or !userRangeWritable(d, sp - 16, 16)) return errno(.fault);
    domain.createThread(d, entry, sp, x0, x1) catch |e| return errno(switch (e) {
        domain.Error.NoThreadSlots => .no_space,
        else => .no_space,
    });
    return errno(.ok);
}

fn sysExit(d: *domain.Domain, code: u64) noreturn {
    domain.claimExit(d, code);
    domain.destroy(d); // marks this very thread exited
    sched.exit();
}

/// A user range the kernel may READ through the live TTBR0 mapping.
/// Window ranges must lie inside one live mapping: a buffer can be
/// unmapped, so the copy that follows runs with the window pinned
/// (uaccessEnter before the check, uaccessLeave after the copy) and an
/// unmap on another core waits for it.
fn userRangeOk(d: *domain.Domain, ptr: u64, len: u64) bool {
    const end = ptr +% len;
    if (end < ptr) return false;
    const in_image = ptr >= shared.user_image_base and end <= d.image_end_va;
    if (in_image) return domain.touchRange(d, ptr, len);
    const in_stack = ptr >= d.stack_base and end <= d.stack_top;
    return in_stack or domain.windowRangeOk(d, ptr, len, false);
}

/// A user range the kernel may WRITE: like userRangeOk minus the
/// read-only pages (text, the granted blob). A kernel store into a page
/// the user cannot write would be an EL1 permission fault — a panic the
/// caller could provoke — so writable syscalls check this instead.
fn userRangeWritable(d: *domain.Domain, ptr: u64, len: u64) bool {
    const end = ptr +% len;
    if (end < ptr) return false;
    const in_data = ptr >= d.text_end_va and end <= d.image_end_va;
    if (in_data) return domain.touchRange(d, ptr, len);
    const in_stack = ptr >= d.stack_base and end <= d.stack_top;
    return in_stack or domain.windowRangeOk(d, ptr, len, true);
}

fn errno(e: shared.Errno) u64 {
    return @intFromEnum(e);
}
