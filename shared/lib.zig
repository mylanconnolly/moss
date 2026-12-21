//! Cross-boundary ABI and protocol types shared by the kernel, userspace,
//! host-side tests, and (eventually) MCU leaf nodes. This module is the IDL:
//! everything here must compile identically for every target, so it may not
//! import kernel or userspace code and may not allocate. It is the wire
//! and nothing more: GUI logic that is not a contract between processes
//! (layout, text editing, icons) lives in the toolkit, lib/ui.

const std = @import("std");

/// The flattened-devicetree parser (lib/dt.zig), for the two that read
/// one: the kernel (its memory, cores and interrupt controller) and
/// dtsvc (the devices). Only builds that wire the `dt` module in may
/// name it.
pub const dt = @import("dt");
pub const picker = @import("filepicker.zig");
pub const check = @import("check.zig");
pub const apps = @import("apps.zig");
/// What a unit file may say: init, the lint and the Editor read it.
pub const units = @import("units.zig");
pub const menus = @import("menus.zig");
pub const keyboard = @import("keyboard.zig");
pub const display = @import("display.zig");
pub const web = @import("web.zig");
pub const js = @import("js.zig");
test {
    _ = picker;
    _ = apps;
    _ = units;
    _ = menus;
    _ = keyboard;
    _ = display;
    _ = web;
}

pub const version: std.SemanticVersion = .{ .major = 0, .minor = 0, .patch = 0 };

/// Generational handle: the only form in which kernel object identity crosses
/// the ABI. Slot indexes a domain's cap table; the generation is bumped on
/// slot reuse so a stale handle can never resurrect authority. 40 bits of
/// generation means a slot reused once per microsecond takes ~35 years to
/// wrap.
pub const Handle = packed struct(u64) {
    slot: u24,
    generation: u40,

    pub const invalid: Handle = .{ .slot = 0, .generation = 0 };

    pub fn eql(a: Handle, b: Handle) bool {
        return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
    }
};

/// Syscall numbers. aarch64: x8 the number, x0..x5 arguments, x0 the
/// result; x86_64: rax the number, rdi rsi rdx r10 r8 r9 the arguments
/// and results (slot 0 the result). The slot names below (x1, x2 …)
/// are the aarch64 spelling of "result slot 1, 2 …".
/// IPC calls additionally return message words in x1..x4 and a received cap
/// handle (or 0) in x5.
pub const Syscall = enum(u64) {
    log = 1,
    yield = 2,
    sleep = 3,
    exit = 4,
    /// call(channel, w0..w3, cap) -> reply w0..w3, cap
    call = 5,
    /// recv(channel) -> msg w0..w3, cap; x6 = caller badge, x7 = reply
    /// token. A server may recv again before replying (up to 8 callers
    /// pending) — deferred replies, each answered by its token. Errno
    /// client_dead (x6 = the badge) reports a minted identity whose
    /// last cap died: free what was kept for it.
    recv = 6,
    /// reply(channel, w0..w3, cap; x6 = token, 0 = the oldest pending)
    reply = 7,
    notify_create = 8,
    notify_signal = 9,
    /// notify_wait(notification) -> x1 = accumulated bits (cleared)
    notify_wait = 10,
    /// shm_create(pages) -> x1 = handle
    shm_create = 11,
    /// shm_map(handle) -> x1 = va, x2 = pages. The mapping holds a ref
    /// on the buffer until shm_unmap or teardown.
    shm_map = 12,
    /// spawn(spawner, image_shm, arg, chan, flags, limits) -> x1 =
    /// domain_ctl handle. The image is a MOSS image staged in an shm
    /// buffer the caller holds; the kernel copies it into the child (no
    /// kernel image table, no path lookup). The child's name comes from
    /// the image header.
    /// x6 = CPU: permille of one core per period (low 16 bits) | partition
    /// core mask << 16 (reserved for the child alone); 0 = neither.
    spawn = 13,
    /// chan_create() -> x1 = side A handle, x2 = side B handle
    chan_create = 14,
    /// domain_stat(ctl) -> x1 = DomainState, x2 = exit code
    domain_stat = 15,
    /// domain_destroy(ctl) — the one revocation
    domain_destroy = 16,
    /// watch_deaths(notification): deaths of domains this domain spawns are
    /// signaled here; also binds the calling thread so a signal interrupts
    /// its blocked recv (Errno.interrupted)
    watch_deaths = 17,
    /// cap_drop(handle): release one capability
    cap_drop = 18,
    /// mmio_map(device_handle, flags) -> x1 = BAR va, x2 = BAR bytes,
    /// x3 = the function's PCI config page va, x4 = the BAR's index
    /// (device-attribute mappings). `flags` bit 0 (`mmio_read_only`)
    /// maps both read-only: a store faults the caller and never
    /// reaches the device.
    mmio_map = 19,
    /// irq_bind(device_handle, notif_handle, 0): the device's interrupt
    /// line signals the notification; the line is masked until irq_ack
    irq_bind = 20,
    /// irq_ack(device_handle, 0): re-enable the line after handling
    irq_ack = 21,
    /// dma_alloc(pages) -> x1 = va, x2 = device address (physically
    /// contiguous; device address == physical until an IOMMU arrives)
    dma_alloc = 22,
    /// notify_bind(notification): a signal interrupts this thread's
    /// blocked recv (Errno.interrupted) — the ring doorbell hook
    notify_bind = 23,
    /// chan_mint(chan_a, badge) -> x2 = badged channel_b handle. Serving
    /// side only; recv delivers the caller's badge in x6.
    chan_mint = 24,
    /// domain_list(spawner, buf_va, buf_len) -> x1 = record count. Fills
    /// buf with DomainRec records; spawn authority gates seeing the tree.
    domain_list = 25,
    /// sysinfo(spawner) -> x1 = pmem free bytes, x2 = pmem total bytes,
    /// x3 = online cores, x4 = uptime ticks.
    sysinfo = 26,
    /// getrandom(buf_va, len): fill buf with 1..rng_max_request bytes from
    /// the kernel CSPRNG. Ungated — randomness is not authority over any
    /// object (the same standing as reading the counter). Fail-closed:
    /// bad_state until the entropy driver has seeded the pool.
    getrandom = 27,
    /// rng_seed(entropy_handle, buf_va, len): feed rng_min_seed..
    /// rng_max_request bytes of hardware entropy into the kernel pool.
    /// The entropy cap gates it (the virtio-rng driver holds one).
    rng_seed = 28,
    /// timer_arm(notification, period_ticks, bits): signal the
    /// notification with `bits` every `period_ticks` (10 ms ticks); 0
    /// disarms. A clock as a notification — the same wake path as an
    /// IRQ, so a serving thread's recv is interrupted on time.
    timer_arm = 29,
    /// thread_create(entry, x0, x1, stack_top): another thread in this
    /// domain, entering `entry` with x0/x1 on a stack the domain supplies
    /// (its own memory); it shares the cap table. Threads are how a
    /// service makes blocking calls on others' behalf without stalling.
    thread_create = 30,
    /// thread_exit(): end the calling thread only (exit ends the domain).
    thread_exit = 31,
    /// device_info(device_handle) -> x1 = DeviceKind, x2 = requester id
    /// (bus<<8|slot<<3|fn), x3 = BAR bytes
    device_info = 32,
    /// vm_create(hypervisor_handle, ram_pages, vcpus) -> x1 = vm handle,
    /// x2 = the guest RAM mapped into the caller (RW). The guest sees it
    /// at IPA vm_ram_ipa; vCPU 0 runs first, the others come online by
    /// PSCI CPU_ON (a cpu_on exit tells the VMM to run them).
    vm_create = 33,
    /// vm_run(vm_handle, vcpu, resume_value) -> x1 = VmExit, x2..x5 = exit
    /// details; `resume_value` completes a pending mmio_read.
    vm_run = 34,
    /// vm_set(vm_handle, pc, x0, a, b, vcpu): the vCPU's entry point and
    /// first argument; a port may take more (x86_64: a = the guest's page
    /// tables, 0 for the VM's shared ones; b = its stack). vcpu defaults
    /// to 0.
    vm_set = 35,
    /// vm_attach_device(vm_handle, device_handle, bar_ipa, vintid): pass a
    /// device through to the guest — its BAR mapped at bar_ipa in the
    /// guest's stage 2, its DMA translated through the guest's stage 2 by
    /// the SMMU, its interrupt injected as virtual SPI `vintid`.
    vm_attach_device = 36,
    /// window_map(window_handle, page_offset, pages) -> x1 = va (0 when
    /// pages = 0: an enquiry), x2 = the window's physical base, x3 = size.
    window_map = 37,
    /// device_register(ecam_window_handle, requester_id, kind, bar_pa,
    /// bar_len, pin | bar_index << 8 | msix << 16) -> x1 = device handle,
    /// x2 = the message interrupt routed for it (only when the enumerator
    /// set the msix bit — it has a usable MSI-X table — and the platform
    /// routes messages: 0 otherwise, and the device's INTx line is its
    /// interrupt), x3 = the doorbell address the device's MSI-X entry must
    /// target. The ECAM holder's authority.
    /// -> x4 = the MSI data word the device writes (the ITS event id
    /// on aarch64, the vector on x86_64).
    device_register = 38,
    /// vm_cpu_on(vm_handle, vcpu, entry, context): reset that vCPU at
    /// `entry` with `context` in x0 and mark it online — the mechanics
    /// of PSCI CPU_ON; the policy (answering the guest) is the VMM's.
    /// busy = already online, bad_arg = no such vCPU.
    vm_cpu_on = 39,
    /// cycle_hz() -> slot 1 = the cycle counter's rate in Hz (not
    /// authority, like the counter itself: ungated).
    cycle_hz = 41,
    /// clock_get() -> x1 = the Unix time of boot in milliseconds (0 when
    /// unknown), x2 = its source (ClockSource); wall time is x1 plus the
    /// cycle counter's milliseconds. Reading time is not authority.
    clock_get = 42,
    /// clock_set(clock_handle, boot_epoch_ms): the time service sets what
    /// it learned (SNTP); the `clock` grant is the authority.
    clock_set = 43,
    /// shm_unmap(va): undo an shm_map at `va` — the pages leave this
    /// address space and the mapping's ref on the buffer is released.
    /// bad_arg when `va` is not the base of one of this domain's shm
    /// mappings.
    shm_unmap = 40,
    /// chan_same(cap_a, cap_b) -> x1 = 1 if both channel caps (either
    /// side, any badge) name the same channel, else 0. Identity only —
    /// comparing two caps the caller already holds reveals nothing it
    /// does not hold. A service uses it to check that a cap a client
    /// handed it is an endpoint of a service it trusts (the same channel
    /// as a cap it was granted at setup) before it calls on it, so it
    /// never blocks on a stranger's channel. bad_handle if either is not
    /// a channel cap of this domain.
    chan_same = 44,
    /// cap_kind(handle) -> x1 = CapKind: what a capability in the caller's
    /// own table is. A program cannot read its grants, only probe them;
    /// mshrun used to probe slot 2 with `sysinfo`, which an introspect cap
    /// passes too, and took a ledger-reader for a spawner.
    cap_kind = 45,
    /// log_read(introspect, from, buf, len, which) — `which` 0 is the live
    /// log, as below; 1 the previous boot's records from the kept ring
    /// (`shared.keptring`): `pos text\n` lines from position `from` on,
    /// x2 = the first one's position, x3 = where to resume; 2 a
    /// `keptring.Info` into buf; 3 releases (zeroes) the previous
    /// boot's records. One authority for all four.
    /// log_read(introspect, from, buf, len) -> x1 = bytes copied, x2 = the
    /// offset they start at (`from`, or later when the ring has dropped
    /// the older bytes — the reader then resumes at a line boundary),
    /// x3 = the log's head (the offset the next line will get). The
    /// kernel keeps the recent log — every line any domain or the kernel
    /// printed — in a ring; the introspect cap (or a spawner) reads it,
    /// the same authority that sees the ledger.
    log_read = 46,
    /// platform_register(platform_handle, kind, mmio_pa, mmio_len, intid)
    /// -> x1 = a device handle: register a device the platform describes
    /// outside any bus (a devicetree UART) — one page-aligned register
    /// range and at most one interrupt (0 = none). The devicetree
    /// enumerator's call (dtsvc), as device_register is pcisvc's; the
    /// platform capability is root's boot grant, handed to it. The
    /// kernel refuses a range that is RAM, one it drives itself or the
    /// PCI windows, and an interrupt that is not a free shared line.
    platform_register = 47,
    /// console_claim(uart_device_handle) -> x1 = the log offset to read
    /// from. The caller's driver now owns the console UART outright: the
    /// kernel stops writing it and only appends log lines to its ring,
    /// which the owner prints (console_read). The device's interrupt
    /// notification is signalled when there are lines to print. busy if
    /// another domain holds the console; the kernel takes it back when
    /// the owner dies, and to panic.
    console_claim = 48,
    /// console_read(uart_device_handle, from, buf, len) -> x1 = bytes
    /// copied (whole lines), x2 = the offset they start at, x3 = the
    /// log's head. The console owner's log_read; `from` also
    /// acknowledges every byte before it as printed, which is what the
    /// kernel reprints if it has to take the console back.
    console_read = 49,
    /// devicetree_map(platform_handle) -> x1 = the address of the
    /// firmware's devicetree blob, mapped read-only into the caller,
    /// x2 = its length. bad_state on a machine that has none.
    devicetree_map = 50,
    /// boot_args(platform_handle, buf, len) -> x1 = bytes copied: the
    /// arguments firmware passed at boot (the Pi's cmdline.txt, the
    /// boot loader's command line), as given. The kernel reads its own
    /// keys from them and interprets no others; the platform's holder
    /// reads the rest (which partition the system is on).
    boot_args = 51,
    /// dma_window(device_handle) -> x1 = CPU address, x2 = size, x3 =
    /// bus address: the block of memory kept for the DMA of the devices
    /// behind this controller, for its driver to set as the one inbound
    /// window. Only for the controller of a link that has such a block
    /// (the Pi 5's external PCIe link); bad_state otherwise.
    dma_window = 52,
    /// dma_shm(device_handle, pages) -> x1 = shm handle, x2 = the
    /// address the device uses: a physically contiguous buffer, mapped
    /// uncached wherever it is mapped, for a platform device whose DMA
    /// nothing translates (the Pi 5's display controller). bad_state for
    /// any other device: a PCI function's DMA and a translated or kept
    /// one's come from `dma_alloc`.
    dma_shm = 53,
    /// dma_confine(device_handle, framebuffer_handle, on) -> x1 = the
    /// IOMMU's control register after, x2 = 1 when it was already so:
    /// switch on (on = 1) the IOMMU in front of a platform device whose
    /// driver asks for it (the Pi 5's display controller), the frame
    /// buffer device's range granted first for the rest of the boot;
    /// its `dma_shm` buffers are granted from then on. on = 0: back off,
    /// as found. bad_state for a device with no such IOMMU.
    dma_confine = 54,
    /// dma_refused(device_handle) -> x1 = DMA refusals by the device's
    /// IOMMU since boot, x2 = the last one's address, x3 = 1 while it
    /// translates. bad_state for a device with no such IOMMU.
    dma_refused = 55,
    /// mem_commit(va, len) -> x1 = pages that became committed. Commit
    /// [va, va+len) of the caller's own .bss (the image's range past
    /// what it loads; page-aligned, not empty, inside it: else bad_arg).
    /// Each page not yet committed is charged to the caller's account
    /// chain and a frame is set aside for it, so its first touch cannot
    /// fail; it reads as zero. All or nothing. No capability: a domain
    /// spends only its own account. no_space when refused, x1 = why:
    /// 1 an account in the chain is full (the log names the chain), 2 the
    /// machine's free frames are promised, 3 the domain's kernel-object
    /// account has no room for the page tables. Until images declare
    /// their commit (ROADMAP, the memory decision) every page starts
    /// committed, so this matters only after a mem_decommit.
    mem_commit = 56,
    /// mem_decommit(va, len) -> x1 = pages given back. The caller's own
    /// .bss range as for mem_commit: each committed page's frame and
    /// charge go back; a later touch is a fault (the supervisor's, or
    /// the domain dies: "touched uncommitted memory"), and a syscall
    /// asked to copy there answers fault, until a mem_commit makes it
    /// again, zero. bad_state once a device that translates through the
    /// domain's tables has been handed to it (its memory stays put);
    /// no_space when its kernel-object account cannot hold the map.
    mem_decommit = 57,
    _,
};

/// What `cap_kind` answers: the capability types a user program can hold.
pub const CapKind = enum(u64) {
    none = 0,
    debug_log = 1,
    channel_a = 2,
    channel_b = 3,
    notification = 4,
    shm = 5,
    spawner = 6,
    domain_ctl = 7,
    window = 8,
    device = 9,
    entropy = 10,
    introspect = 11,
    hypervisor = 12,
    clock = 13,
    vm = 14,
    platform = 15,
};

/// A bus driver's service to the drivers of the devices behind it.
pub const BusReq = union(enum(u64)) {
    /// Answered once the bus is configured: `up` when the devices behind
    /// it can be reached at the addresses the platform describes.
    ready: void,
    /// Let the devices behind the bus read and write memory (PCI bus
    /// mastering). What they can reach is the kernel's to confine, not
    /// the bus driver's; `up` when it is on.
    master: void,
    /// Have the device behind the bus deliver its interrupt `line` (the
    /// bus's own numbering of its devices' sources) to the machine's
    /// interrupt controller. `edge` 0: as a level, one delivery, then
    /// nothing until `interrupt_ack`. `edge` 1: the source pulses
    /// (the board's devicetree says which a source is), and every
    /// pulse is delivered; `interrupt_ack` then does nothing. A
    /// pulsing source armed as a level loses the pulses that come
    /// before the acknowledgement. `up` when it is armed; `down` when
    /// this bus cannot (the caller then has no interrupt, and says so).
    /// Which line of the machine's controller it arrives on is the
    /// device capability's, bound through the kernel as any other.
    interrupt: struct { line: u64, edge: u64 },
    /// The device's interrupt was serviced: deliver again if the
    /// source is still asserted, and on its next assertion.
    interrupt_ack: struct { line: u64 },
    /// The caller's device is halted and does nothing on its own: it
    /// holds no address to read or write. Said by a driver whose device
    /// the boot may have left running (RP1's USB controllers), before
    /// it asks for `master`. A bus whose devices share one master bit
    /// (RP1's) turns it on only when every such device has said so
    /// (`shared.busgate`); `master` waits until then. `up` always.
    quiet: void,
};

/// `platform_register`'s interrupt argument: the line, and this bit
/// when the line carries pulses, not a level (a message interrupt
/// turned into a line).
pub const platform_intid_edge: u64 = 1 << 16;

/// `mmio_map`'s flags: map the device read-only, for a program that
/// must only look (the Pi's display probe).
pub const mmio_read_only: u64 = 1 << 0;

pub const BusResp = union(enum(u64)) {
    up: void,
    down: void,
};

/// A network card's address as the word a platform device carries
/// (`platform_register`'s last argument, `device_info`'s fourth
/// result): the six bytes, first in the low byte. 0 is "none".
pub fn macIdent(mac: [6]u8) u64 {
    var v: u64 = 0;
    for (mac, 0..) |b, i| v |= @as(u64, b) << @intCast(i * 8);
    return v;
}

pub fn identMac(ident: u64) ?[6]u8 {
    if (ident == 0 or ident >> 48 != 0) return null;
    var mac: [6]u8 = undefined;
    for (&mac, 0..) |*b, i| b.* = @truncate(ident >> @intCast(i * 8));
    return mac;
}

/// A pin driver's service. Which pin is the channel's badge, never a
/// word in the message.
pub const PinReq = union(enum(u64)) {
    /// From the supervisor's unbadged channel only: the reply attaches
    /// a channel badged for `pin`. Refused while the pin has a holder.
    derive: struct { pin: u64 },
    /// Make the pin an output at this level.
    drive: struct { high: u64 },
    /// Stop driving it. Also done when the holder's last cap dies.
    release: void,
    /// -> level
    read: void,
    /// Hand the pin to one of RP1's peripherals: `alt` is the pin's
    /// alternate function number (pin 45's 0 is PWM1's fourth channel).
    function: struct { alt: u64 },
    /// The pin's pull resistor: 0 none, 1 down, 2 up. A pin block
    /// that cannot say refuses.
    pull: struct { mode: u64 },
};

pub const PinResp = union(enum(u64)) {
    ok: void,
    level: struct { high: u64 },
    refused: void,
};

/// One reset line of a reset controller, asked of its driver over a
/// channel badged for that line (`derive` is the supervisor's, as for
/// pins and clocks). A line held in reset keeps its hardware stopped.
pub const ResetReq = union(enum(u64)) {
    /// From the supervisor's unbadged channel only: the reply attaches
    /// a channel badged for `line`. Refused while the line has a holder
    /// or for one the driver does not hand out.
    derive: struct { line: u64 },
    /// Put the hardware in reset.
    assert: void,
    /// Let it out.
    deassert: void,
    /// -> held: is it in reset now?
    status: void,
};

pub const ResetResp = union(enum(u64)) {
    ok: void,
    held: struct { in_reset: u64 },
    refused: void,
};

/// A disk's partitions, asked of the service that read its table
/// (`parts`). It holds the whole disk and reads only the table; what it
/// hands out is a channel straight to the disk's driver for one
/// partition's sectors (`BlkReq.derive`), so no read or write passes
/// through it. A holder of this channel can reach every partition; the
/// table itself, and the space between partitions, only the whole
/// disk's holder can.
pub const PartReq = union(enum(u64)) {
    /// -> count: how many slots the table has (128), or 0 with no
    /// table. The table is read again at every question, so a
    /// rewritten one is seen.
    count: void,
    /// -> info, or refused for an unused or unusable slot.
    info: struct { index: u64 },
    /// -> info for the whole disk: `first` 0, `sectors` its size, and
    /// `kind` 1 when it has a partition table, 0 when it has none.
    disk: void,
    /// The reply attaches a block channel (`BlkReq`) to partition
    /// `index` and nothing else.
    derive: struct { index: u64 },
    /// The same for the partition whose own GUID is these 16 bytes
    /// (`lo` the first eight, little-endian); refused when the table
    /// has none.
    derive_id: struct { lo: u64, hi: u64 },
};

/// `InitRequest.disk_info`'s slot for the disk itself.
pub const disk_whole: u64 = 0xffff_ffff;

pub const PartResp = union(enum(u64)) {
    ok: void,
    count: struct { n: u64 },
    /// `kind`: 0 another system's, 1 the firmware's boot partition,
    /// 2 a mossfs volume (`lib/parttable.zig` Kind).
    info: struct { kind: u64, first: u64, sectors: u64 },
    refused: void,
};

/// The system volume's key service (`user/unlock.zig`), asked by the
/// supervisor on the filesystem service's behalf once a passphrase has
/// opened the key record. Answered on the unbadged channel only.
pub const VolReq = union(enum(u64)) {
    /// -> words: the volume key's first and second eight bytes.
    key_lo: void,
    /// -> words: its third and fourth.
    key_hi: void,
    /// The reply attaches a block channel to the partition's sectors
    /// after the key record: the filesystem's.
    disk: void,
};

pub const VolResp = union(enum(u64)) {
    ok: void,
    words: struct { a: u64, b: u64 },
    /// No key: the passphrase was never right, or the partition is not
    /// a system volume's.
    refused: void,
};

/// One clock of a clock controller, asked of its driver over a channel
/// badged for that clock (`derive` is the supervisor's, as for pins).
pub const ClockReq = union(enum(u64)) {
    /// From the supervisor's unbadged channel only: the reply attaches
    /// a channel badged for `clock` (the devicetree binding's number).
    /// Refused while the clock has a holder or for one the driver does
    /// not know.
    derive: struct { clock: u64 },
    /// Run the clock as near `hz` as its divider reaches. -> running
    run: struct { hz: u64 },
    /// Stop it. Also done when the holder's last cap dies.
    stop: void,
};

pub const ClockResp = union(enum(u64)) {
    ok: void,
    /// The rate it now runs at.
    running: struct { hz: u64 },
    refused: void,
};

/// What a machine measures about itself, the same from any machine: a
/// board's supply rails, its temperatures, a fan's speed, a laptop's
/// battery, as a list of named readings. Whatever driver holds the
/// measuring hardware answers this, on its own channel beside its own
/// protocol (the request tags are in a range of their own, so the two
/// cannot be mistaken); a consumer is given `{ tag: sensors, unit: <that
/// driver>, index: N }` for each and names no hardware.
///
/// `sample` measures and says how many readings there are; `name` and
/// `read` then index that sample, which stands until the next one.
/// One thing measured several ways is several readings with one name
/// (a rail's volts, amps and watts; a fan's speed and its duty);
/// `total` in watts, when present, is everything the driver can
/// account for.
pub const SensorReqTag = enum(u64) { sample = 0x5057_0000, name, read, source };

pub const SensorReq = union(SensorReqTag) {
    /// -> sample
    sample: void,
    /// -> name
    name: struct { index: u64 },
    /// -> reading
    read: struct { index: u64 },
    /// Who is answering, for a reader's "from" column. -> name
    source: void,
};

pub const SensorKind = enum(u64) { volts = 0, amps = 1, watts = 2, celsius = 3, rpm = 4, percent = 5 };

pub const SensorResp = union(enum(u64)) {
    sample: struct { n: u64 },
    /// Up to 24 bytes (`wordsToStr`).
    name: struct { a: u64, b: u64, c: u64 },
    /// A `SensorKind`, and the amount in millionths of its unit, as a
    /// two's-complement i64 (a temperature can be below zero).
    reading: struct { kind: u64, micro: u64 },
    /// No such reading, or this machine measures nothing.
    none: void,
};

/// A USB host controller's driver, asked what is plugged into it.
/// Reading only: nothing here moves a byte to or from a device.
pub const UsbReqTag = enum(u64) { count = 0x5553_0000, device, name, port, tally, wrapper, derive, iface, open, control, next };

pub const UsbReq = union(UsbReqTag) {
    /// -> count
    count: void,
    /// The `index`-th device (from 0, in port order). -> device
    device: struct { index: u64 },
    /// One of its names: `which` 0 the product's, 1 the maker's.
    /// -> name
    name: struct { index: u64, which: u64 },
    /// One of the controller's ports (from 1), as its register reads.
    /// -> port
    port: struct { port: u64 },
    /// How the driver has been woken. -> tally
    tally: void,
    /// The registers around the controller where it sits in a
    /// vendor's wrapper (RP1's). -> wrapper, or none
    wrapper: void,
    /// The supervisor only. A channel held to one class of interface
    /// (3: keyboards and mice; 8: storage), which is all its holder
    /// may ask about or touch. `class`: the class | a protocol of it
    /// << 8 | 1 << 16 where the channel is held to that protocol
    /// alone (class 3's 1: keyboards, 2: mice). No interface has two
    /// holders. Class 0: a channel that may only ask what is plugged
    /// in. -> ok + the channel
    derive: struct { class: u64 },
    /// A class's holder only, as are the three after it. The
    /// `index`-th interface of the holder's class on any device
    /// (from 0). -> iface, or none past the last
    iface: struct { index: u64 },
    /// Start an interface: its device is configured and its interrupt
    /// endpoint towards the host asked from then on, each answer a
    /// report `next` hands over. -> ok
    open: struct { id: u64 },
    /// A request of the class's own to the interface: `setup` is the
    /// eight bytes of a control transfer's setup, the first the low
    /// byte, and `data` up to eight bytes it sends the device (its
    /// length is the setup's; a keyboard's lights are one). Refused
    /// unless it is a class request to this interface, towards the
    /// device. -> ok
    control: struct { id: u64, setup: u64, data: u64 = 0 },
    /// Wait for what comes next for the holder: a report from an
    /// open interface, or word that the interfaces of its class are
    /// no longer what they were (one came, one went: ask again with
    /// `iface`). The first `next` answers `changed`. -> report, changed
    next: void,
};

pub const UsbResp = union(enum(u64)) {
    /// How many devices; how many ports the controller has; whether
    /// the controller came up (0: this machine has none, or it failed
    /// and the log says how).
    count: struct { n: u64, ports: u64, up: u64 },
    /// `ids`: vendor << 16 | product. `class`: class << 16 | subclass
    /// << 8 | protocol, the device's own or its first interface's.
    /// `where`: the port | lib/usb.zig's `Speed` << 8. Above the
    /// class's 24 bits: how many interfaces it has << 24 | how many
    /// of them a class's driver has started << 32.
    device: struct { where: u64, ids: u64, class: u64 },
    /// Up to 24 bytes (`wordsToStr`).
    name: struct { a: u64, b: u64, c: u64 },
    /// `status`: the port's status and control register (xHCI's
    /// PORTSC). `slot`: the device slot of what is on it, 0 for none.
    /// `tried`: 1 where something is plugged in and was looked at.
    port: struct { status: u64, slot: u64, tried: u64 },
    /// `woken`: interrupts taken | times a question found a change no
    /// interrupt had told of << 32. `state`: the controller's status
    /// register | its command register << 32. `events`: port-change
    /// events read | 1 << 32 where the interrupt is armed | reports
    /// read from started interfaces (keys, a mouse's movements) << 33
    /// (23 bits) | how many class channels are held << 56.
    tally: struct { woken: u64, state: u64, events: u64 },
    /// Synopsys's registers: `a` control | USB 2 PHY << 32, `b` USB 3
    /// PHY | user control 1 << 32, `id` what the controller says it is.
    wrapper: struct { a: u64, b: u64, id: u64 },
    ok: void,
    /// `id` names the interface in `open`, `control` and a report
    /// (it is not reused when the device is pulled out and another
    /// put in). `kind`: its subclass << 8 | its protocol. `endpoint`:
    /// its interrupt endpoint towards the host: the largest report in
    /// bytes, or 0 where it has none.
    iface: struct { id: u64, kind: u64, endpoint: u64 },
    /// `from`: the interface's id | the report's length << 48. `a`,
    /// `b`: its first sixteen bytes, the first the low byte of `a`.
    report: struct { from: u64, a: u64, b: u64 },
    changed: void,
    none: void,
};

/// The board's firmware, asked through its one driver: numbers, never
/// a firmware message.
pub const FwReq = union(enum(u64)) {
    /// -> cpu
    cpu: void,
    /// -> power
    power: void,
    /// Set the processor's clock, held within the firmware's limits.
    /// Only on the driver's control endpoint (a unit file's `control:
    /// true`); refused (`failed`) on any other. -> cpu
    set_cpu: struct { hz: u64 },
    /// The picture the firmware puts on the monitor: asks the firmware
    /// for its frame buffer, at the size the firmware itself chose.
    /// -> screen
    screen: void,
    /// One of the firmware's clocks, by its number in the firmware's
    /// list (4 core, 13 the HDMI encoders', 14 the pixel valves', 16
    /// the display compositor's). A question only. -> clock
    clock: struct { id: u64 },
    /// 24 bytes of the monitor's EDID as the firmware read it: block
    /// `block` from byte `at`. Block 0 is asked of the firmware when
    /// `at` is 0 and kept for the rest. -> bytes
    edid: struct { block: u64, at: u64 },
    /// The display hand-over (the `hvsown` trial, DESIGN "The Pi's
    /// display controller, stage 2"): mark one of the display's clocks
    /// as an operating system's (the firmware's SET_CLOCK_STATE, on),
    /// as Linux's clk-raspberrypi does when vc4 enables it. Only the
    /// display's clocks (4 core, 9 pixel, 13 the HDMI encoders', 14 the
    /// pixel valves', 16 the compositor's), and only on the control
    /// endpoint; refused (`failed`) otherwise. -> switched
    display_clock_on: struct { id: u64 },
    /// Tell the firmware its display driver is to stop
    /// (NOTIFY_DISPLAY_DONE, what vc4 sends before it takes the
    /// display). Not undone on this boot. Only on the control endpoint.
    /// -> done
    display_done: void,
};

pub const FwResp = union(enum(u64)) {
    /// The processor's clock: now, and the least and most the firmware
    /// will set.
    cpu: struct { hz: u64, min_hz: u64, max_hz: u64 },
    /// The core voltage in microvolts, the processor's clock as the
    /// firmware measures it, and its under-voltage and throttling
    /// record (bits 0..3 now, 16..19 since boot).
    power: struct { core_uv: u64, measured_hz: u64, throttled: u64 },
    /// The firmware's frame buffer. `size` is its width, and its
    /// height above bit 32; `format` the bytes in a row, and the bits
    /// in a pixel as the firmware says them above bit 32 (the bytes
    /// in a row are the ones to believe); `where` its physical
    /// address, and its length above bit 32. A number only: no memory
    /// comes with it. All zero when the firmware has no picture.
    screen: struct { size: u64, format: u64, where: u64 },
    /// A clock: its rate now and the most the firmware will set, in
    /// Hz, and its state (bit 0 on, bit 1 the firmware has no such
    /// clock), each 0 when not answered.
    clock: struct { hz: u64, max_hz: u64, state: u64 },
    /// 24 bytes, little-endian in three words. Asked past the end of
    /// a block, the rest are zero.
    bytes: struct { a: u64, b: u64, c: u64 },
    /// A clock's state (bit 0 on, bit 1 no such clock) before the
    /// request and after it, and what the firmware answered to it.
    switched: struct { before: u64, after: u64, answer: u64 },
    /// The firmware took the message: its status word and the tag's
    /// response word, as it wrote them.
    done: struct { status: u64, tag: u64 },
    /// The firmware did not answer.
    failed: void,
};

/// The enumerator's service: `next` hands over the next device cap.
pub const PciReq = union(enum(u64)) {
    next: void,
};

pub const PciResp = union(enum(u64)) {
    /// + cap attachment: a device, of this DeviceKind.
    device: struct { kind: u64 },
    done: void,
};

/// Why a guest stopped (vm_run's x1).
pub const VmExit = enum(u64) {
    none = 0,
    /// x2 = IPA, x3 = size, x4 = register index (the next vm_run's
    /// resume_value is the loaded value).
    mmio_read = 1,
    /// x2 = IPA, x3 = size, x4 = value.
    mmio_write = 2,
    /// x2 = 0 for WFI, 1 for WFE.
    wfi = 3,
    /// A hypercall (HVC): x2..x5 = the guest's x0..x3. The next vm_run's
    /// resume_value becomes the guest's x0 — the VMM answers it (PSCI
    /// included: the kernel speaks none of it).
    hvc = 4,
    /// x2 = ESR, x3 = the guest's ELR, x4 = its ESR: something the
    /// hypervisor does not handle.
    fault = 6,
    /// A host interrupt; just run again.
    interrupted = 7,
    /// A trapped SMC, answered like an HVC (x2..x5 = x0..x3, resume_value
    /// -> x0).
    smc = 9,
    /// Port I/O (x86_64): x2 = port, x3 = size; a read's value is the
    /// next vm_run's resume_value, a write's value is x4.
    pio_read = 10,
    pio_write = 11,
};

pub const vm_ram_ipa: u64 = 0x4000_0000;

pub const SpawnFlags = struct {
    pub const grant_log: u64 = 1 << 0;
    pub const grant_spawner: u64 = 1 << 1;
    /// Grant the A (serving) side of the channel in x3 instead of B.
    pub const chan_side_a: u64 = 1 << 2;
    /// Grant the system boot blob (bootfs archive); va/len arrive in x3/x4.
    pub const grant_bootfs: u64 = 1 << 3;
    /// Grant read-only introspection (domain_list, sysinfo) WITHOUT spawn
    /// authority — for tools that look but never create.
    pub const grant_introspect: u64 = 1 << 4;
    /// Grant the right to set the wall clock (the time service).
    pub const grant_clock: u64 = 1 << 5;
    /// Grant the hypervisor: the right to create and run virtual machines
    /// (a VMM unit). The system init honours it; a session init never.
    pub const grant_hypervisor: u64 = 1 << 6;
};

/// Where the kernel's idea of wall time came from.
pub const ClockSource = enum(u64) { none = 0, rtc = 1, set = 2 };

/// Domain lifecycle as reported by domain_stat.
pub const DomainState = enum(u64) {
    alive = 0,
    dying = 1,
    dead = 2,
};

/// One row of domain_list: fixed 72-byte little-endian record, written
/// into the caller's buffer by the kernel and decoded with the helpers
/// below — typed introspection, no text scraping.
pub const DomainRec = struct {
    id: u32,
    state: DomainState,
    threads: u8,
    name: [16]u8, // NUL-padded
    exit_code: u64,
    kobj_kb: u64, // used KB << 32 | limit KB
    user_kb: u64, // used KB << 32 | limit KB
    /// The CPU budget: the domain's permille limit (0 = none) | its
    /// partition core mask << 16. (Until 2026-09-17 the high word carried
    /// the last budget period's spend, which only ticked for a domain
    /// with a budget and read zero for everything else; `cpu_total` is
    /// the spend.)
    cpu_budget: u64,
    /// The parent domain's id (0 for root), so a reader can draw the tree.
    parent: u32 = 0,
    /// Lifetime CPU cycles: two readings give a rate over any interval.
    cpu_total: u64 = 0,

    pub const size = 72;

    pub fn encode(r: *const DomainRec, out: *[size]u8) void {
        std.mem.writeInt(u32, out[0..4], r.id, .little);
        out[4] = @intCast(@intFromEnum(r.state));
        out[5] = r.threads;
        out[6] = 0;
        out[7] = 0;
        @memcpy(out[8..24], &r.name);
        std.mem.writeInt(u64, out[24..32], r.exit_code, .little);
        std.mem.writeInt(u64, out[32..40], r.kobj_kb, .little);
        std.mem.writeInt(u64, out[40..48], r.user_kb, .little);
        std.mem.writeInt(u64, out[48..56], r.cpu_budget, .little);
        std.mem.writeInt(u32, out[56..60], r.parent, .little);
        @memset(out[60..64], 0);
        std.mem.writeInt(u64, out[64..72], r.cpu_total, .little);
    }

    pub fn decode(b: *const [size]u8) DomainRec {
        return .{
            .id = std.mem.readInt(u32, b[0..4], .little),
            .state = std.enums.fromInt(DomainState, b[4]) orelse .dead,
            .threads = b[5],
            .name = b[8..24].*,
            .exit_code = std.mem.readInt(u64, b[24..32], .little),
            .kobj_kb = std.mem.readInt(u64, b[32..40], .little),
            .user_kb = std.mem.readInt(u64, b[40..48], .little),
            .cpu_budget = std.mem.readInt(u64, b[48..56], .little),
            .parent = std.mem.readInt(u32, b[56..60], .little),
            .cpu_total = std.mem.readInt(u64, b[64..72], .little),
        };
    }

    pub fn nameSlice(r: *const DomainRec) []const u8 {
        var n: usize = 0;
        while (n < r.name.len and r.name[n] != 0) n += 1;
        return r.name[0..n];
    }
};

test "DomainRec codec round trip" {
    var name: [16]u8 = @splat(0);
    @memcpy(name[0..5], "fssvc");
    const r: DomainRec = .{
        .id = 7,
        .state = .alive,
        .threads = 2,
        .name = name,
        .exit_code = 0,
        .kobj_kb = (123 << 32) | 1024,
        .user_kb = (2048 << 32) | 4096,
        .cpu_budget = 500 | (0xf << 16),
        .parent = 3,
        .cpu_total = 1 << 40,
    };
    var buf: [DomainRec.size]u8 = undefined;
    r.encode(&buf);
    const d = DomainRec.decode(&buf);
    try std.testing.expectEqual(r.cpu_budget, d.cpu_budget);
    try std.testing.expectEqual(r.parent, d.parent);
    try std.testing.expectEqual(r.cpu_total, d.cpu_total);
    try std.testing.expectEqual(r.id, d.id);
    try std.testing.expectEqual(r.state, d.state);
    try std.testing.expectEqual(r.threads, d.threads);
    try std.testing.expectEqualStrings("fssvc", d.nameSlice());
    try std.testing.expectEqual(r.kobj_kb, d.kobj_kb);
    try std.testing.expectEqual(r.user_kb, d.user_kb);
}

/// Syscall results: 0 is success, anything else is one of these.
pub const Errno = enum(u64) {
    ok = 0,
    bad_handle = 1,
    denied = 2,
    fault = 3,
    bad_arg = 4,
    nosys = 5,
    /// The other end of the channel is gone. In-flight operations complete
    /// with this — a blocked call returns it the moment the peer dies.
    peer_dead = 6,
    busy = 7,
    bad_state = 8,
    no_space = 9,
    /// A bound notification fired while this thread was blocked in recv;
    /// drain it with notify_wait, then resume receiving.
    interrupted = 10,
    /// recv only: the last cap carrying a badge this server minted is
    /// gone (x6 = the badge). The side is still open — other clients
    /// live on — but this one will never call again: release its
    /// buffer and state, then the badge may be minted afresh.
    client_dead = 11,
    /// call only: the channel is served by the caller's own domain (the
    /// last recv on it came from here), so the call could only be
    /// answered by the thread that is now blocked in it — refused
    /// instead of deadlocking. A service that calls on a cap a client
    /// handed it meets this when the client hands back one of the
    /// service's own endpoints.
    self_call = 12,
    _,
};

/// The catalog of program images. The kernel holds no image table: every
/// program lives in the boot archive at `img/<name>` (imagePath), and a
/// spawner stages the bytes it wants to run into a shared buffer the
/// kernel copies from (see spawn). The numbering exists so the fabric
/// wire, certificate image masks, and init's topology can name an image
/// compactly; it couples to nothing in the kernel.
pub const ImageId = enum(u64) {
    hello = 0,
    pingpong = 1,
    root = 2,
    init = 3,
    services = 4,
    sandbox = 5,
    blk = 6,
    fs = 7,
    net = 8,
    fabric = 9,
    cons = 10,
    shell = 11,
    rng = 12,
    ps = 13,
    ls = 14,
    vmm = 15,
    pcisvc = 16,
    users = 17,
    mshrun = 18,
    dnsd = 19,
    clock = 20,
    dotd = 21,
    gpusvc = 22,
    gpucli = 23,
    term = 24,
    inputsvc = 25,
    gsh = 26,
    compcli = 27,
    focuscli = 28,
    trustcli = 29,
    readercli = 30,
    fontsvc = 31,
    fontcli = 32,
    ptrcli = 33,
    fontpush = 34,
    localeupd = 35,
    localesvc = 36,
    clipsvc = 37,
    medit = 38,
    filepicker = 39,
    chooser = 40,
    webpage = 41,
    webpagecli = 42,
    jsrun = 43,
    webnode = 44,
    webexit = 45,
    uart = 46,
    ramblk = 47,
    rng200 = 48,
    dtsvc = 49,
    rp1pins = 50,
    pciebrcm = 51,
    thermal = 52,
    rp1clocks = 53,
    vcfw = 54,
    parts = 55,
    partdrill = 56,
    sdhci = 57,
    unlock = 58,
    nvme = 59,
    brcmreset = 60,
    sysinstall = 61,
    sysupdate = 62,
    socpins = 63,
    xhci = 64,
    usbhid = 65,
    passform = 66,
    /// The picture viewer: the script runner built with a region for
    /// a picture's pixels (user/pictures.zig).
    pictures = 67,
    /// The log keeper: the machine's log, written to the system volume.
    logkeep = 68,
    /// The notice service: one per graphical session, the list of the
    /// user's notices, who posted each, and what has been answered.
    noticesvc = 69,
    /// The machine's notice hub: system units post the facts they own;
    /// each session's notice service subscribes and pulls.
    noticehub = 70,
    /// The hub's link to other nodes: follows the nodes its
    /// administrator chose and puts their machine notices in this hub,
    /// and offers this hub's to the nodes that follow it.
    hublink = 71,
    /// A read-only look at the Raspberry Pi 5's display hardware (the
    /// HVS and its pixel valves) as the firmware left it, to the log.
    hvsprobe = 72,
    /// The Raspberry Pi 5's display controller's driver: adopts the
    /// firmware's pipeline and flips between two buffers (`FlipReq`).
    /// Tried for one boot only (`try=hvs`); with arg bit 0 on a software
    /// model of the controller, for the QEMU drill.
    hvsdrv = 73,
    /// The msh checker: reads a copy of a document's text and says what
    /// is wrong with it (shared/check.zig), for the Editor.
    mshcheck = 74,
    /// The seat's keyboard service: the keyboards' drivers' raw keys
    /// through the layout, the shortcut table, repeat and the
    /// accessibility filters, to the compositor (lib/keymap.zig).
    keysvc = 75,
    /// The list service: known-bad sites, fetched on a schedule,
    /// compiled to sorted hashes, asked over a channel (`SiteReq`).
    sitecheck = 76,
    /// The list service's drill fixture: an https server of synthetic
    /// lists on loopback (user/sitefix.zig).
    sitefix = 77,
    /// The machine measured, one line a result (user/bench.zig, `bench`).
    bench = 78,
    /// The domain drill's committed-memory probe (user/memprobe.zig).
    memprobe = 79,
};

/// Services init knows how to activate. Discovery is by protocol id over
/// init's channel — never by global name.
/// Encode a message union into the four IPC data words: word 0 is the tag,
/// words 1..3 the payload fields (u64s, at most three). This is the seed of
/// the comptime IDL: protocol types written once here compile identically
/// into both sides' stubs.
pub fn encodeMsg(comptime T: type, val: T) [4]u64 {
    var out: [4]u64 = @splat(0);
    out[0] = @intFromEnum(val);
    switch (val) {
        inline else => |payload| {
            const P = @TypeOf(payload);
            if (P != void) {
                const fields = @typeInfo(P).@"struct".fields;
                comptime std.debug.assert(fields.len <= 3);
                comptime var i = 1;
                inline for (fields) |f| {
                    comptime std.debug.assert(f.type == u64);
                    out[i] = @field(payload, f.name);
                    i += 1;
                }
            }
        },
    }
    return out;
}

pub fn decodeMsg(comptime T: type, words: [4]u64) ?T {
    const Tag = @typeInfo(T).@"union".tag_type.?;
    const tag = std.enums.fromInt(Tag, words[0]) orelse return null;
    switch (tag) {
        inline else => |t| {
            const P = @FieldType(T, @tagName(t));
            if (P == void) return @unionInit(T, @tagName(t), {});
            var p: P = undefined;
            comptime var i = 1;
            inline for (@typeInfo(P).@"struct".fields) |f| {
                @field(p, f.name) = words[i];
                i += 1;
            }
            return @unionInit(T, @tagName(t), p);
        },
    }
}

/// The first typed protocol: a trivial calculator, used by the Phase 4
/// demo. A request may carry a shared-memory cap with a greeting.
pub const CalcRequest = union(enum(u64)) {
    add: struct { a: u64, b: u64 },
    greet: void,
};

pub const CalcReply = union(enum(u64)) {
    sum: struct { value: u64 },
    hi: void,
};

/// Fault messages delivered to a supervisor channel (fault-as-message).
pub const FaultMsg = union(enum(u64)) {
    fault: struct { esr: u64, far: u64, elr: u64 },
};

/// Init's front-channel protocol: ask to be connected to a service; the
/// reply attaches a fresh channel-B cap for it.
pub const InitRequest = union(enum(u64)) {
    /// What a unit of this init's was granted and given, as its unit
    /// file says and as this init made it so. +shm buffer, filled with
    /// an mshl record: `{ unit, app, grants: [word], gives: [{ tag,
    /// by, of, ro, held }] }`. `by` is how it was given (`session`:
    /// handed on from what the session holds; `unit`: a channel to
    /// another unit; `fs`: a view of a folder; `init`: this init's own
    /// channel; and the rest by their names), `of` is which, and
    /// `held` is whether there was one to give. `index` counts this
    /// init's units from 0. -> `listed { n }`, the text's length;
    /// `failed` past the last unit.
    unit_grants: struct { index: u64 },
    /// What disks the machine has and how each is divided, for an
    /// administrator to read. `disk` counts the machine's partition
    /// services from 0; `slot` is a slot of that disk's table, or
    /// `disk_whole` for the disk itself. -> `disk` or `part`; `failed`
    /// past the last disk, for an unused slot, and from a session's
    /// own init, which has no disks. Numbers only: no channel to a
    /// disk or a partition is handed out by this.
    disk_info: struct { disk: u64, slot: u64 },
    /// Read explicit app metadata without starting anything. +shm buffer,
    /// filled with apps.Record; start/next are opaque unit-table cursors.
    apps: struct { start: u64 = 0 },
    /// Connect to a service UNIT by NAME (two words, up to 16 bytes),
    /// lazily starting it (or restarting a stopped one) and supervising
    /// it — `start NAME` and `dial NAME` both reach a unit this way.
    connect_named: struct { a: u64, b: u64 },
    /// Deliberate stop by name: the instance is destroyed and supervision
    /// will not restart it (a connect starts it again).
    stop_named: struct { a: u64, b: u64 },
    /// + a buffer cap: fill it with `UnitRec`s for every unit init knows,
    /// and reply `listed { n }`. `svc` reads the table this way — no fixed
    /// catalog of service ids.
    list: void,
    /// Install the boot archive's programs into the attached `img/` view
    /// (+ view cap): content-addressed `img/<digest>` files plus the
    /// manifests beside them (`img/<name>.msh`). Idempotent — present images are skipped.
    install: void,
    /// Shut the machine down (action = PowerAction) by ending this init:
    /// it revokes its units and exits with the matching power exit code.
    /// A session init's parent (the session manager) forwards the request
    /// to its own init; the system init is root, whose exit code the
    /// kernel answers with PSCI off or reset.
    power: struct { action: u64 },
    /// + a buffer cap: fill it with the machine's SysStats words (init
    /// reads them with its spawner) and reply `stats { n }`. What a task
    /// manager shows about the machine itself — memory, cores, load —
    /// reaches a session app this way: coarse facts, through its own init.
    stats: void,
    /// The asking unit's own end of a `named: true` service again, as
    /// its unit file gives it under `tag` (the `index`-th of that tag):
    /// introduced afresh, because the service was started again and the
    /// end the unit was handed at its start died with the old one. Init
    /// knows which unit asks from the badge of the end of this channel
    /// it handed that unit (`{ tag: init, self: true }`), never from
    /// anything said; a give the unit's file does not make is refused.
    /// -> `connected` + the new end.
    reintroduce: struct { tag: u64, index: u64 },
};
pub const PowerAction = enum(u64) { off = 1, restart = 2 };
/// A driver's exit when its device is there and has nothing in it to
/// serve: an empty card slot. Not a failure, and not the driver's to
/// hide as one: init records it the way it records a unit that is not
/// for this machine (said once in the log, no restart, no notice), and
/// what was to be served from it is simply not there. A medium that is
/// present and fails still exits with the driver's own failure code.
pub const exit_no_medium: u64 = 240;
/// The exit code of a domain the kernel killed for touching memory it
/// had not committed (DESIGN, "Committed memory"): a fault like any
/// other (0xdead) but said apart, so a host can tell its user why.
pub const exit_uncommitted: u64 = 0xdeadc;
/// Root exit codes the kernel reads as power requests (drills' own codes
/// stay below; 0 is a clean shutdown too).
pub const exit_power_off: u64 = 241;
pub const exit_power_restart: u64 = 242;
pub fn powerExit(action: PowerAction) u64 {
    return if (action == .restart) exit_power_restart else exit_power_off;
}

pub const InitReply = union(enum(u64)) {
    /// `disk_info` answered for a whole disk: the name of the unit
    /// that drives it (two words), and its size.
    disk: struct { a: u64, b: u64, sectors: u64 },
    /// `disk_info` answered for a partition (`PartResp.info`'s words).
    part: struct { kind: u64, first: u64, sectors: u64 },
    apps: struct { n: u64, total: u64, next: u64 },
    connected: void,
    failed: struct { err: u64 },
    listed: struct { n: u64 },
    stopped: void,
    installed: struct { n: u64 },
    /// A power request accepted: this init is going down.
    powering: void,
    /// `stats` answered: the buffer holds n SysStats words.
    stats: struct { n: u64 },
};

/// The machine record `sysinfo` writes into a buffer, as u64 word
/// indexes: the memory totals, the online core count, uptime, the cycle
/// counter and its rate (so two readings give an interval), the frames
/// promised, then one busy-cycle count per core. Coarse machine facts,
/// no domain named. `free_bytes` is what can still be had: the free
/// frames less those promised to memory programs have committed and
/// not yet touched (DESIGN, "Committed memory"), which no other
/// allocation may take; `promised_bytes` is those.
pub const SysStats = struct {
    pub const free_bytes = 0;
    pub const total_bytes = 1;
    pub const cores = 2;
    pub const uptime_ticks = 3;
    pub const now_cycles = 4;
    pub const cycle_hz = 5;
    pub const promised_bytes = 6;
    pub const head_words = 7;
};

/// One unit as `svc` and the Activity app see it, packed into a buffer
/// by init's `list`: the supervision facts (up, restarts, stopped by
/// request, the last exit code) and what the unit costs right now,
/// which init reads from the ctl cap it holds (`domain_stat`'s resource
/// view) — so a session app sees its own session's apps, and only those,
/// with no introspect grant.
pub const UnitRec = struct {
    name: [16]u8, // NUL-padded
    up: u8,
    restarts: u32,
    max_restarts: u32,
    /// used KB << 32 | limit KB, as DomainRec packs them.
    kobj_kb: u64 = 0,
    user_kb: u64 = 0,
    /// CPU spend since the previous `list`, in permille of one core.
    cpu: u64 = 0,
    /// The last death's exit code (0 until the unit has died once).
    exit_code: u64 = 0,
    threads: u8 = 0,
    /// Stopped by request (`stop_named`): down and not to be restarted.
    stopped: u8 = 0,
    /// Has an `app:` record: an application, not a service.
    app: u8 = 0,

    pub const size = 64;

    pub fn encode(r: *const UnitRec, out: *[size]u8) void {
        @memset(out, 0);
        @memcpy(out[0..16], &r.name);
        out[16] = r.up;
        std.mem.writeInt(u32, out[20..24], r.restarts, .little);
        std.mem.writeInt(u32, out[24..28], r.max_restarts, .little);
        std.mem.writeInt(u64, out[28..36], r.kobj_kb, .little);
        std.mem.writeInt(u64, out[36..44], r.user_kb, .little);
        std.mem.writeInt(u64, out[44..52], r.cpu, .little);
        std.mem.writeInt(u64, out[52..60], r.exit_code, .little);
        out[60] = r.threads;
        out[61] = r.stopped;
        out[62] = r.app;
    }

    pub fn decode(b: *const [size]u8) UnitRec {
        return .{
            .name = b[0..16].*,
            .up = b[16],
            .restarts = std.mem.readInt(u32, b[20..24], .little),
            .max_restarts = std.mem.readInt(u32, b[24..28], .little),
            .kobj_kb = std.mem.readInt(u64, b[28..36], .little),
            .user_kb = std.mem.readInt(u64, b[36..44], .little),
            .cpu = std.mem.readInt(u64, b[44..52], .little),
            .exit_code = std.mem.readInt(u64, b[52..60], .little),
            .threads = b[60],
            .stopped = b[61],
            .app = b[62],
        };
    }

    pub fn nameSlice(r: *const UnitRec) []const u8 {
        return std.mem.sliceTo(&r.name, 0);
    }
};

test "UnitRec round-trips every field" {
    var name: [16]u8 = @splat(0);
    @memcpy(name[0..6], "editor");
    const r: UnitRec = .{ .name = name, .up = 1, .restarts = 2, .max_restarts = 3, .kobj_kb = (5 << 32) | 1024, .user_kb = (300 << 32) | 16384, .cpu = 125, .exit_code = 7, .threads = 4, .stopped = 1, .app = 1 };
    var buf: [UnitRec.size]u8 = undefined;
    r.encode(&buf);
    const d = UnitRec.decode(&buf);
    try std.testing.expectEqualStrings("editor", d.nameSlice());
    try std.testing.expectEqual(r, d);
}

// ----------------------------------------------------------------- users
//
// Users are a userspace notion: a user is an Ed25519 identity kept in a
// record (`conf/users/<name>.msh`, lib/usercred.zig), a session is a
// domain the session manager (usersvc) spawns under the user's budgets
// with a view of the user's home and nothing else, and logging out is
// destroying that domain. The manager holds the unlocked identity for
// the session's lifetime (custody); the session never sees the seed.
// Names and passphrases travel through the client's attached buffer.

pub const SessReq = union(enum(u64)) {
    attach_buf: void, // + shm cap
    /// Authenticate and start a session; the reply names it.
    login: struct { name: u64, pass: u64 }, // each word: off | len<<32
    /// Block until the session's domain exits; it is torn down on reply.
    wait: struct { sid: u64 },
    /// Destroy the session now.
    logout: struct { sid: u64 },
    // Sharing between users (from a session's own badged sess cap; the
    // badge names the caller, never a word in the message). A share is
    // a view the owner derived from its home, offered under a name to
    // one user. It STANDS until unshared: the manager records path and
    // mode, and re-offers it every time the owner logs in (the view
    // itself dies with the owner's session; the next login derives it
    // again from the owner's root view).
    /// + view cap: offer it as `name` to `user`. `badge` is the view's
    /// badge on the owner's home filesystem (derive's answer), so the
    /// manager can revoke it through the owner's root view later, with
    /// bit 63 set when the share is read-write; `user_path` packs two
    /// buffer words in 16-bit fields — user_off | user_len<<16 |
    /// path_off<<32 | path_len<<48 — the path and mode being what the
    /// manager derives again at the owner's next login.
    share: struct { name: u64, user_path: u64, badge: u64 }, // name: off | len<<32
    /// Withdraw an offer: the holder's calls fail from now on.
    unshare: struct { name: u64 },
    /// List offers made to me and by me: an mshl table literal lands in
    /// my buffer; the reply is `data { len }`.
    shares: void,
    /// Take an offer made to me: the reply attaches the view cap.
    accept: struct { name: u64 },
    /// Change my passphrase (from a session's badged cap): the old one
    /// proves the identity, the seed is sealed again under the new one
    /// and the record rewritten — where the home lives (a session on a
    /// remote home is refused with sess_err 9: change it there). Words
    /// into my buffer, each at most 256 bytes; both wiped after.
    passwd: struct { old: u64, new: u64 },
    /// From another node's session manager (through the fabric): the
    /// user's record, 24 bytes per chunk — `chunk { a, b, c }` while
    /// bytes remain, `data { len }` once past the end, `denied` when
    /// there is no such user. The name travels in two words (16 bytes),
    /// since no buffer crosses the wire.
    record: struct { name_a: u64, name_b: u64, chunk: u64 },
    /// A remote home. The manager where the user is logging in asks the
    /// manager that holds the home for a LEASE: `home_challenge` names
    /// the user and answers a 24-byte nonce in `chunk` with a lease cap
    /// attached (a badged copy of the holder's channel); on that cap the
    /// asker attaches a buffer, puts the identity's signature over
    /// "moss-home-lease" ‖ nonce at buf[sig_off..+64], and sends
    /// `home_lease`; verified against the record's public key, the
    /// answer is `ok` with a rw view of the home's ciphertext directory
    /// attached, which the asker gives its own home service as backing.
    /// The key never leaves the asker; the holder ships only ciphertext.
    /// One lease or local session per home at a time (sess_err 6 =
    /// busy, 7 = bad proof); the lease ends when its cap dies.
    home_challenge: struct { name_a: u64, name_b: u64 },
    home_lease: struct { sig_off: u64 },
    /// Is there a user on this machine at all? `ok` when a record
    /// exists, `denied` when none does: the login screen asks, and
    /// where there is none offers to make the first.
    enrolled: void,
    /// Make a user, from a name and a passphrase (words into the
    /// caller's buffer, as `login`'s). The one way a user is made by a
    /// person, whoever asks:
    ///
    ///   - the unbadged holder (the login screen), only while no
    ///     record exists: the machine's first user, an administrator
    ///     whatever `policy` says;
    ///   - an administrator's session, at any time.
    ///
    /// Anyone else is `denied`. `policy`: bit 63, an administrator;
    /// the rest, the size the user's home may grow to in KB, 0 for no
    /// limit of its own (the volume's free space is the limit, shared
    /// with every other home that has none). sess_err 6: a name that
    /// cannot be used; 10: there is a user of that name. The
    /// passphrase seals the new identity and is kept nowhere.
    add_user: struct { name: u64, pass: u64, policy: u64 },
    /// The machine is going down: put on the medium what every open
    /// home has been told, and answer `ok` when each has committed.
    /// The unbadged holder's to ask (init, which started this service
    /// and is about to destroy it). The sessions are not ended: there
    /// is no time for that; their homes are made whole.
    settle: void,
    /// What a user's home may grow to, in KB (0: no limit of its own),
    /// from an administrator's session; anyone else is `denied`. The
    /// record is rewritten and the home takes the size when it is next
    /// opened. A home is never made smaller: a limit below what it has
    /// is what it may not grow past. sess_err 2: no such user; 9: the
    /// home is on another node, and is set there.
    set_disk: struct { name: u64, kb: u64 },
    /// The machine's users, as an mshl table literal in my buffer:
    /// `{ name, admin, disk, open, you }` each (`disk` in bytes, 0 for
    /// no limit; `open`, signed in now). Reply `data { len }`. An
    /// administrator's session is told of every user; anyone else's
    /// of its own alone.
    users: void,
    /// Make a user an administrator or stop them being one, from an
    /// administrator's session. sess_err 2: no such user; 9: the home
    /// is on another node; 12: they are the last administrator, and a
    /// machine with none could never have another.
    set_admin: struct { name: u64, on: u64 },
    /// Remove a user: their record, their standing shares and their
    /// home, which cannot be had back. From an administrator's
    /// session. sess_err 2: no such user; 11: they are signed in;
    /// 12: the last administrator; 13: yourself.
    remove_user: struct { name: u64 },
    /// Whether this name and passphrase are an administrator's: the
    /// passphrase unseals the record and the record says so. `.ok` or,
    /// after a pause, `.denied`, which does not say which was wrong.
    /// No session is opened. For a front door that lets an
    /// administrator through to something that is not a session (the
    /// serial console's system shell); the unbadged holder's to ask.
    check: struct { name: u64, pass: u64 },
    /// A subscription to the machine's notices for this session: a
    /// read-only end of the hub, minted for the session's audience
    /// (administrators' notices too when the user is one), which the
    /// manager decides from the record, never from the asker. Asked on
    /// the session's `hubfeed` end alone, the one thing it may ask.
    /// -> ok + the end; sess_err 2: this manager holds no hub.
    hub_watch: void,
};

pub const SessResp = union(enum(u64)) {
    ok: void,
    session: struct { sid: u64 },
    exited: struct { code: u64 },
    /// Unknown user, wrong passphrase, or a record that will not parse:
    /// one answer, so the response never says which.
    denied: void,
    /// A data literal of `len` bytes waits in the caller's buffer.
    data: struct { len: u64 },
    /// 24 bytes of a record, little-endian words, zero-padded (or a
    /// lease challenge's nonce).
    chunk: struct { a: u64, b: u64, c: u64 },
    sess_err: struct { code: u64 },
};

/// What a remote home's lease signature covers, with the nonce.
pub const home_lease_label = "moss-home-lease";

// ------------------------------------------------------------ image store
//
// `img/` on the volume is content-addressed: a program lives at
// img/<digest>, digest = hex of SHA-256(image)[0..16] (32 chars), so an
// image can never change under its name and a loader verifies what it
// stages before it spawns. A manifest `img/<name>.msh` maps a name to its digest, one
// "name digest" line each — the only text in the store, at the admin
// boundary like conf/.
pub const img_digest_hex_len: usize = 32;
/// A program's manifest sits beside its image in a store: `img/<name>.msh`,
/// an mshl record `{ image: "<digest>", grant: [...], give: [...] }` —
/// the digest names the content, the rest says what the program is
/// handed when run.
pub const img_manifest_ext = ".msh";

// ----------------------------------------------------------- boot protocol
//
// How a program receives its world. Spawn grants only what fits in flags
// (log, spawner, bootfs, introspect) plus one channel; everything else —
// device caps, other services' channels, buffers, views, secrets,
// arguments — arrives as typed messages on that boot channel before
// `go`. The spawner (init, msh, a boot driver) is whoever holds the caps;
// the program need not know who. Tags name what a cap is FOR; the
// program maps tags to its own state. This is the one setup protocol:
// drivers, services, and run tools all start by taking it.

pub const CapTag = enum(u64) {
    console = 1, // a console channel
    console_buf = 2, // the console's byte buffer (shm)
    view = 3, // a filesystem view
    device = 4, // a device: its registers, interrupt line and DMA identity
    entropy = 6, // the right to seed the kernel pool
    buf = 7, // a shared buffer the program should map (service staging)
    disk = 8, // a block service channel
    net = 9, // a network view
    init = 10, // an init front channel (re-wiring, service control)
    fabric = 11, // the fabric service's channel
    spawner = 12, // spawn authority
    /// A result buffer (shm): a program run by msh writes its result
    /// there as an mshl data literal (NUL-terminated) and msh returns it
    /// as the command's value — structured output, no text to re-parse.
    out = 13,
    /// The platform's PCI config space window (bus 0), for the enumerator.
    ecam = 14,
    /// The platform's 32-bit MMIO window BARs are placed in.
    mmio = 15,
    /// The session manager's channel (usersvc: login, wait, logout).
    sess = 16,
    /// A settings view: the system layer of a program's configuration.
    conf = 17,
    /// The home tier (`home/`), for the session manager alone.
    home = 18,
    /// A program store: a read-only view whose root is an `img/`
    /// directory (the system's), so a shell can run programs it does
    /// not hold in its own store.
    store = 19,
    /// The standing shares (`conf/shares/`), for the session manager.
    shares = 20,
    // 21 (was `roots`): trust roots are read from the assets tier now
    // (a view), not handed as a file cap — see `assets_dir`.
    /// A TLS server's certificate chain (PEM), handed as a file under a
    /// tag (a mapped buffer: a u64 length, then the bytes); the matching
    /// private key comes as a `secret`.
    cert = 22,
    /// The display server's channel (gpusvc): a client drives the surface
    /// protocol (create_surface, commit) over it.
    display = 23,
    /// The seat's keyboard service (keysvc, `KeyReq`): the compositor
    /// reads key events over it.
    keys = 24,
    /// The system font service's channel (fontsvc): a client lays out and
    /// rasterizes text through it (shared glyph atlas), so type is
    /// consistent and scaled the same everywhere.
    font = 25,
    /// A pointer service's channel (inputsvc in pointer mode): the
    /// compositor reads the tablet's absolute position + buttons over it.
    ptr = 26,
    /// The locale service's channel (localesvc): a client formats numbers,
    /// dates and money through it and reads/sets the session's locale, so the
    /// whole session's formatting follows one shared choice — the way a
    /// display or font cap is a channel to its service. (Was a read-only view
    /// of assets/locale, when each process parsed the CLDR db itself.)
    locale = 27,
    /// The clipboard service's channel (clipsvc): a client copies text to
    /// and pastes it from the one shared clipboard through it, so a
    /// selection made in one app can be pasted into another — the same
    /// service-behind-a-cap shape as the font and locale services.
    clip = 28,
    /// The seat's output-control endpoint: display modes, menus, struts.
    /// One badge per compositor, handed by the session to its desktop
    /// chrome (bar, dock, Settings) — every user's session gets one, so it
    /// is not an admin authority; it is not given to ordinary applications,
    /// and the compositor refuses surface and reader operations on it.
    display_control = 29,
    /// User-mediated selected-document broker; confers no ambient filesystem view.
    picker = 30,
    /// Privileged receiver for user-selected document handoffs.
    documents = 31,
    /// The network service's control endpoint: configure interfaces
    /// (`iface_configure`). Held by the desktop's Settings, and by a
    /// session only when the session manager passes it (an administrator).
    net_control = 32,
    /// The machine's init — its front channel — handed to a session so an
    /// administrator's app can start and stop the machine's units (a
    /// guest node's VMM). The session manager passes it only to an
    /// administrator's session; a session's own `init` is the session's.
    sysinit = 33,
    /// A read-only view of the assets tier (trust roots, fonts): what a
    /// program that speaks TLS or rasterizes text itself needs, and what
    /// a session forwards to its apps — the browser is the first.
    assets = 34,
    /// The platform capability: for the devicetree enumerator, which
    /// maps the tree with it and registers the devices it finds.
    platform = 35,
    /// The driver of the bus a device sits behind (a PCIe link's host
    /// controller): a program whose device is reached through that bus
    /// asks it `BusReq.ready` first and proceeds on `up`.
    bus = 36,
    /// One pin of a pin controller, as a channel to its driver badged
    /// for that pin (`PinReq`): the holder drives, reads or lets go of
    /// that pin and no other.
    pin = 37,
    /// A driver that measures something about the machine
    /// (`SensorReq`): its temperatures, rails, fans, to read. A
    /// program may be given several, each at an `index`.
    sensors = 38,
    /// One clock of a clock controller, as a channel to its driver
    /// badged for that clock (`ClockReq`): the holder runs or stops
    /// that clock and no other.
    devclock = 39,
    /// The board's firmware driver (`FwReq`): the processor's clock
    /// and voltage, to read.
    firmware = 40,
    /// One reset line of a reset controller, as a channel to its
    /// driver badged for that line (`ResetReq`).
    devreset = 41,
    /// Whose word a service takes: a public key (or the statement that
    /// there is none) from the image, handed as a file under a tag.
    /// The update service's, for an update's manifest.
    trust = 42,
    /// A USB host controller's driver (`UsbReq`): what is plugged
    /// into its ports, to read. A program may be given several, each
    /// at an `index`.
    usb = 43,
    /// A read-only view of the system's documentation (the archive's
    /// `docs/`, the pages the site is built from): what `help` reads.
    /// A session manager forwards it to its sessions.
    docs = 44,
    /// The picture broker (a second selected-document broker, whose
    /// documents are pictures): what Files offers a picture through.
    /// Its receiver is the viewer's `documents`.
    pictures = 45,
    /// A folder of the system volume (`state/update`) where an update
    /// is kept between its fetching and its writing: handed to the
    /// users service, and by it to an administrator's session alone. A
    /// home is too small for a system image and is not where one
    /// belongs.
    staging = 46,
    /// The kept log (`state/log` on the system volume), read-only: what
    /// the log keeper wrote of this boot and the boots before it. The
    /// users service is handed a view of it and hands one to an
    /// administrator's session alone, as `introspect` is honoured only
    /// there: the log is every domain's.
    logs = 47,
    /// The log keeper's control endpoint: forget kept boots and set the
    /// limits on what is kept. The keeper is the one writer of the kept
    /// log; this is how an administrator asks it. Handed, like `logs`,
    /// to an administrator's session alone.
    logctl = 48,
    /// The session's notice service, as this program: post a notice,
    /// see and clear the ones it posted, wait for one to be answered.
    /// A channel badged by the service for the unit it was given to,
    /// which init introduced by name (`IntroReq`): the service knows
    /// which unit posted, and stamps that on the notice; nothing the
    /// program says names it.
    notices = 49,
    /// The notice service's control endpoint: every notice of the
    /// session, read and dismissed, its buttons pressed. What the top
    /// bar draws from; no application holds it.
    noticectl = 50,
    /// The notice service's preferences end: do not disturb, the muted
    /// sources, the names of the sources and their counts, and clearing
    /// the whole list. Not the notices' text, and no button pressed:
    /// what Settings holds. Introduced by name like the others (a
    /// `prefs: true` give).
    noticeprefs = 51,
    /// The machine's notice hub (`noticehub`), as this system unit: post
    /// a machine notice about what the unit owns (a network joined, a
    /// unit that failed), replace it by its key, withdraw it when the
    /// condition ends. Introduced by name like `notices`: the hub stamps
    /// the unit's name on what it posts. Given only to system units.
    hubpost = 52,
    /// The hub's issuer end (a `control: true` give): mints read-only
    /// subscriptions, each for one audience (everyone, or
    /// administrators), and reads the hub as an administrator's would.
    /// What the session manager holds, to hand each session a
    /// subscription for its user.
    hubwatch = 53,
    /// A session's way to its subscription to the machine's notices: a
    /// channel to the session manager, badged for the session, that asks
    /// for one thing only (`SessReq.hub_watch`): a read-only end of the
    /// hub for this session's audience, which the manager decides from
    /// the user's record. Asked again whenever the end dies (the hub was
    /// started again). What the session's notice service holds.
    hubfeed = 54,
    /// A display controller's driver, to the compositor that draws for
    /// it (`FlipReq`): the driver holds the controller and its display
    /// list; the compositor composes into the buffers the driver hands
    /// it and asks for each to be shown. The Raspberry Pi 5's `hvs`
    /// driver: the standing display (`hvsflip`, unless the boot says
    /// `display=firmware`), or one of its trials (`try=hvs` ...).
    flip = 55,
    /// A channel from init that only init holds the other end of: what
    /// a unit file marks `late: true` is handed over it once the unit
    /// it comes from is up, not when this unit starts (the screen's
    /// display driver, which waits on the system volume that the screen
    /// itself asks the passphrase for). A `BootReq.cap` on it is init's.
    late = 56,
    /// The msh checker's channel (mshcheck, `check.Req`): the Editor
    /// hands it a copy of a document's text and gets back what is wrong
    /// with it, so a parser fault ends the checker, never the domain
    /// holding the unsaved text.
    check = 57,
    /// A channel from init badged for this unit that asks one thing,
    /// `InitRequest.reintroduce`: one of the unit's own `{ unit: ... }`
    /// gives again, from the instance that is up now (started for it if
    /// the last one died). Given by `{ tag: again, self: true }`: the
    /// Editor asks for its checker again after the checker's domain
    /// ended, and can ask init for nothing else.
    again = 58,
    /// A names-only view of a program store (`shared.derive_names`): its
    /// folder's listing and nothing else, so the holder knows which
    /// programs there are (`img/<name>.msh`) and can read none of them.
    /// Index 0 the user's own store (img/ in the home), 1 the system's.
    /// What the msh checker holds, to complete `run NAME` and `use NAME`.
    programs = 59,
    /// A keyboard's driver (`KbdReq`): the keys as the device says them
    /// (an evdev code, down or up) and its lights. What the seat's
    /// keyboard service (keysvc) holds, one per driver (index 0 the
    /// virtio keyboard's, 1 the USB keyboards').
    raw = 60,
    /// The keyboard layouts database (assets/keyboard/layouts.db, a file
    /// of the archive under this tag): keysvc's, so the passphrase that
    /// opens the system volume is typed on a layout before any volume
    /// is open.
    layouts = 61,
    /// The seat keyboard service's control endpoint (`KeyCtlReq`, a
    /// `control: true` give of keysvc): the session's layouts, repeat,
    /// Compose key and accessibility filters, and which layout types.
    /// The session's settings, top bar and shell hold it.
    keyboard_control = 62,
    /// The machine's list service (`sitecheck`, `SiteReq`): ask whether
    /// a host or URL is on a list of known-bad sites, and read the
    /// lists' status. The asking end, which every graphical session is
    /// handed and forwards to the browser: it can make the service fetch
    /// or read nothing.
    sitecheck = 63,
    /// The list service's control end (a `control: true` give): enable
    /// and disable lists, add and remove an administrator's own, update
    /// now. Handed by the users service to an administrator's session
    /// alone, as `net_control` is.
    sitecheck_control = 64,
};

pub const cap_tag_count = 65;

/// The display controller's driver (user/hvsdrv.zig), asked by the
/// compositor over a `flip` cap. Three words a message.
pub const FlipReq = union(enum(u64)) {
    /// The compositor's screen: `size` its width, its height above bit
    /// 32; `pitch` the row length of the firmware's buffer and `addr`
    /// its address, as the firmware's driver reported them. The driver
    /// adopts the running pipeline only if it is exactly that one, and
    /// writes its lists. -> `adopted`, or `failed` (FlipWhy).
    attach: struct { size: u64, pitch: u64, addr: u64 },
    /// Buffer `index` (0 or 1), for the compositor to draw in; 2 and 3
    /// are the pointer's two images (64x64 ARGB, premultiplied, 256
    /// bytes a row), `refused` when there is no pointer plane on this
    /// boot. -> `buffer` + its shm cap.
    buffer: struct { index: u64 },
    /// Show buffer `index` in pixel format `px` (0 5-6-5, 1 XRGB8888):
    /// the driver writes the list pointer, which the controller takes
    /// at the start of the next frame, and answers at once (since
    /// 2026-12-11; it used to answer once the frame was seen). ->
    /// `queued`, `refused` (that buffer or format is not to be had;
    /// what was shown still is), or `reverted` (the firmware's picture
    /// is back, and stays for this boot). Until `settle` says `shown`,
    /// the compositor writes neither buffer: the one it left may still
    /// be on the screen, and the new one is about to be.
    flip: struct { index: u64, px: u64 },
    /// The person said keep (the keep question, drawn through the new
    /// path): the trying marker goes. -> `ok`; `refused` by the
    /// standing display, which asks no question.
    keep: void,
    /// The firmware's picture back, now; nothing more is written to the
    /// controller on this boot. -> `reverted`
    revert: void,
    /// What the last flip came to: `pending` while it waits for its
    /// frame (with `wait` 1, the driver waits for it, three frames at
    /// most); else `shown` (the buffer on the screen now), `refused` (a
    /// format change set an error bit: the buffer before is shown
    /// again), or `reverted`.
    settle: struct { wait: u64 },
    /// The pointer, drawn by the controller as a plane of its own (no
    /// buffer is flipped or composed): its image's top left at `x`, `y`
    /// (two's complement: may be off any edge), `flags` bit 0 the image
    /// (2 or 3 above), bit 1 shown. The first time it is shown it is on
    /// trial until `settle` says `shown` with `ptr` 1 (on) or 0 (an
    /// error bit: given up for this boot). -> `queued`, `refused` (no
    /// pointer plane on this boot, or given up: the compositor draws
    /// the pointer itself), or `reverted`. Bit 2: carried by the next
    /// `flip` instead of moved now (no list written for it alone), so
    /// the pointer moves in the frame that shows what was composed with
    /// it (the compositor, while a window is dragged); a pointer on
    /// trial is moved now regardless.
    pointer: struct { x: u64, y: u64, flags: u64 },
    /// The driver's own doorbell for "a flip was seen taken", when it
    /// learns that from the display's vertical blank (the pixel valve's
    /// interrupt, given to it in its unit). -> `ok` + a notification
    /// cap the driver signals each time the flip in flight is seen
    /// taken (or the try ends), so the compositor asks `settle` then
    /// rather than on a clock; `refused` when this driver polls (its
    /// unit chose so): ask `settle` as before. The notification is the
    /// driver's: the compositor waits on it, the driver signals it.
    bell: void,
    /// The frame clock, for a present timed to the frame (DESIGN, "A
    /// present timed to the frame"), offered only by a driver whose unit
    /// says so (the standing display, hvsflip, arg bit 12). -> `clock`: the
    /// estimated time of the latest vertical blank and a frame's length,
    /// in ticks of the system counter (`usys.cycles`, which the
    /// compositor reads too), and the blank at which the last buffer
    /// flip was seen taken (0: not known); `pending`: offered, but none
    /// to give now (the interrupt was asleep and is woken by this ask,
    /// or too few blanks seen yet): present as soon as due; `refused`:
    /// not offered (the unit does not time presents, or the driver
    /// polls): present as soon as due, as always.
    clock: void,
};

pub const FlipResp = union(enum(u64)) {
    /// Adopted: the screen's size, and `flags`: bit 0, the 32-bit step
    /// is allowed on this run (else held at 5-6-5); bit 1, the standing
    /// display (`hvsflip`): no keep question is asked, the driver
    /// confirms its flips itself and says any revert to the
    /// administrators.
    adopted: struct { w: u64, h: u64, flags: u64 },
    /// + the buffer's shm cap: its pages, and its rows' length in each
    /// format (5-6-5 low half, 32-bit high half).
    buffer: struct { pages: u64, pitch: u64 },
    /// `ptr` 1: the pointer is the controller's plane (`FlipReq.pointer`).
    shown: struct { index: u64, px: u64, ptr: u64 = 0 },
    refused: void,
    reverted: struct { why: u64 },
    ok: void,
    failed: struct { why: u64 },
    /// The flip is written; the controller takes it at the next frame.
    queued: struct { index: u64, px: u64 },
    /// The last flip still waits for its frame.
    pending: void,
    /// The frame clock (`FlipReq.clock`): counter ticks.
    clock: struct { at: u64, period: u64, taken: u64 },
};

/// Why the display driver declined (`FlipResp.failed`).
pub const FlipWhy = enum(u64) {
    /// A trying marker from an earlier try was found: nothing touched.
    marked = 1,
    /// The pipeline is not the one this adopts (the log says how).
    not_adopted = 2,
    /// The buffers could not be had.
    no_buffers = 3,
    /// The marker could not be written: not tried.
    no_marker = 4,
    /// Asked out of order, or after a revert.
    bad_state = 5,
    /// The lists did not read back as written.
    readback = 6,
    /// List memory the driver does not own changed when its first list
    /// was written (put back; the trying marker stays).
    foreign = 7,
    /// The HVS's reads could not be confined by its IOMMU (the
    /// `hvsiommu` trial): not switched on, or the firmware's own reads
    /// refused at once (the log says which).
    not_confined = 8,
    /// The vertical blank was to come by interrupt and does not: the
    /// pixel valve or its interrupt not given, its interrupts already
    /// someone's, or none (or too many) arrived when tried (the log
    /// says which). Nothing was written to the HVS; a unit that means
    /// to poll says so (the `hvspoll` trial).
    no_vblank = 9,
};

/// Init's introduction of a client to a service whose unit file says
/// `named: true`. Such a service's own channel is held by its init
/// alone (no `connect_named`, no unit give hands it out); when a unit
/// file gives the service to unit X, init asks it, on that channel, to
/// mint an end for X, and hands X the end. The service files the
/// badge it minted under the name init said, so every later request
/// on that end is known to be X's. `a b c` is the unit's name, up to
/// 24 bytes. A `control: true` give is introduced the same way, as
/// `introduce_control`: the service's control end, for X; a `prefs:
/// true` give as `introduce_prefs`: its preferences end, narrower than
/// control. The tags' values are far from any service's own requests,
/// which arrive on the same channel from others' badges.
///
/// An `alarms: true` give is introduced as `introduce_alarms`: a
/// poster's end that may also set alarms (the notice service lets that
/// end's notices set for a later time break through do not disturb).
/// A service with no such thing treats it as a poster's, or refuses.
pub const IntroTag = enum(u64) { introduce = 0x6e_6f_74_69_63_65, introduce_control = 0x6e_6f_74_69_63_66, introduce_prefs = 0x6e_6f_74_69_63_67, introduce_alarms = 0x6e_6f_74_69_63_68 };
pub const IntroReq = union(IntroTag) {
    introduce: struct { a: u64, b: u64, c: u64 },
    introduce_control: struct { a: u64, b: u64, c: u64 },
    introduce_prefs: struct { a: u64, b: u64, c: u64 },
    introduce_alarms: struct { a: u64, b: u64, c: u64 },
};
pub const IntroResp = union(enum(u64)) {
    /// The end for that unit is attached.
    introduced: void,
    /// The service has no room for another client, or will not serve
    /// that one.
    refused: void,
};

/// The notice service (`noticesvc`). Three kinds of end reach it, each
/// badged per unit by introduction: a poster's (`notices`), the control
/// end (`noticectl`, the top bar's) and the preferences end
/// (`noticeprefs`, Settings'). Each first attaches a buffer, where text
/// crosses both ways: a notice to send (lib/notice.zig's wire form),
/// and the lists it answers with (mshl data). A request on the wrong
/// kind of end is refused with `not_yours`. The preferences requests
/// are answered on the control end too (the bar's do-not-disturb
/// switch); the control end's own (rows, press, dismiss, seen,
/// changes) are not answered on the preferences end.
pub const NoticeReq = union(enum(u64)) {
    /// + shm cap: this end's buffer.
    attach_buf: void,
    // A poster's.
    /// Post the notice in buf[0..len]; with a key the poster used on
    /// a live notice, that notice is updated in place. -> posted.
    send: struct { len: u64 },
    /// The poster's own live notices, as mshl data in buf. -> data.
    list: void,
    /// Clear the poster's own: `id`, or (id 0) the one with the key in
    /// buf[0..key_len], or (both 0) all of them. -> done { n }.
    clear: struct { id: u64, key_len: u64 },
    /// Wait for the poster's notice `id` to be answered, dismissed,
    /// cleared or expired, up to `timeout_ms` (0: no limit). The reply
    /// is held until then. -> answer.
    wait: struct { id: u64, timeout_ms: u64 },
    // The control end's.
    /// Every live notice, newest first, as mshl data in buf. -> data.
    rows: void,
    /// Mark read: `id`, or every notice (0). -> done { n }.
    seen: struct { id: u64 },
    /// The user dismissed `id`. -> done { n }.
    dismiss: struct { id: u64 },
    /// The user pressed the button whose id is in buf[0..len] on
    /// notice `id`. -> done { n }.
    press: struct { id: u64, len: u64 },
    /// What has changed: answered at once when the service's change
    /// count is not `since`, else held until it is or `timeout_ms`
    /// passes (0: answered at once). -> state.
    changes: struct { since: u64, timeout_ms: u64 },
    // The preferences end's (and the control end's).
    /// The preferences, as mshl data in buf: `{ quiet, muted }`. -> data.
    prefs: void,
    /// Do not disturb on (1) or off (0). -> done { n }.
    set_quiet: struct { on: u64 },
    /// Mute (on 1) or unmute (on 0) the source named in buf[0..len].
    /// -> done { n }: 1 when it changed.
    mute: struct { len: u64, on: u64 },
    /// The sources the service knows (every unit introduced to post,
    /// every name in the list or muted), each with whether it is muted
    /// and its live and unread counts, as mshl data in buf. -> data.
    sources: void,
    /// Dismiss every live notice. -> done { n }.
    dismiss_all: void,
    // Notices set for a later time (lib/noticetime.zig, round 6).
    /// A poster's: set the notice in buf[0..len] (noticetime's wire
    /// form: when, how it repeats, its options, then the notice) to
    /// appear later, as this poster's; the poster may exit. A key it
    /// used on one waiting replaces that one. -> posted { id }.
    schedule: struct { len: u64 },
    /// What is waiting: a poster's own, the control end's every one
    /// (with its sender), as mshl data in buf. -> data.
    scheduled: void,
    /// Cancel one waiting: `id`, or (id 0) the one with the key in
    /// buf[0..key_len]; a poster its own only. -> done { n }.
    cancel: struct { id: u64, key_len: u64 },
    /// Switch one waiting on (1) or off (0); a poster its own only.
    /// -> done { n }: 1 when it changed.
    enable: struct { id: u64, on: u64 },
};
pub const NoticeResp = union(enum(u64)) {
    /// The notice's id; `replaced` 1 when a key updated one in place.
    posted: struct { id: u64, replaced: u64 },
    /// The answer is in buf[0..len].
    data: struct { len: u64 },
    done: struct { n: u64 },
    /// How a wait ended (lib/notice.zig `Outcome`) and, for a press,
    /// the button's index.
    answer: struct { how: u64, button: u64 },
    /// The change count; the unread count (muted sources' left out) in
    /// the low 32 bits of `counts` and the live count in the high; and
    /// `flags` (bit 0: do not disturb is on).
    state: struct { serial: u64, counts: u64, flags: u64 },
    /// Not done, and why (lib/notice.zig `Refusal`).
    refused: struct { why: u64 },
};

/// The machine's notice hub (`noticehub`, lib/hub.zig is its logic).
/// Every end is badged by the hub: a poster's (`hubpost`, introduced by
/// the unit's name, so the hub stamps who posted), the issuer
/// (`hubwatch` with `control: true`: the session manager's), and the
/// read-only subscriptions the issuer mints, one per session, each for
/// one audience. The hub holds no capability into anyone: a subscriber
/// pulls (`changes`, `rows`) with a cursor, the hub's change count. A
/// cursor belongs to one start of the hub (its `nonce`): a subscriber
/// that sees another nonce drops what it had and reads afresh. Text
/// crosses through the end's buffer, as with the notice service.
pub const HubReq = union(enum(u64)) {
    /// + shm cap: this end's buffer.
    attach_buf: void,
    /// A poster's: post the notice in buf[0..len] (lib/notice.zig's
    /// wire form) for `audience` (lib/hub.zig `Audience`: 0 everyone,
    /// 1 administrators). With a key the poster has a live notice
    /// under, that one is replaced (a new sequence number). -> posted.
    send: struct { len: u64, audience: u64 },
    /// A poster's: withdraw its live notice with the key in
    /// buf[0..key_len] (the condition ended). -> done { n }.
    withdraw: struct { key_len: u64 },
    /// What changed since change count `since`: -> state, at once.
    /// A subscriber's and the issuer's (and a poster's, for its own).
    changes: struct { since: u64 },
    /// The rows this end may see whose sequence number is above
    /// `since`, and the numbers of every live one, as mshl data in buf
    /// (`{ nonce, serial, rows, live }`). A poster sees its own. -> data.
    rows: struct { since: u64 },
    /// The issuer's: mint a subscription for `admins` (0: everyone's
    /// notices only; 1: an administrator's, everything). -> issued + cap.
    issue: struct { admins: u64 },
    // Across the fabric (round 5).
    /// The issuer's: mint a relay for `node`, whose rows will be for
    /// `admins` (1) or everyone (0) here. Every row put on it is stamped
    /// with that node by the hub. -> relay { nonce, serial } (the
    /// cursor the hub keeps for that node) + cap.
    issue_relay: struct { node: u64, admins: u64 },
    /// A relay's: put the row in buf[0..len] (lib/hub.zig `encodePut`:
    /// its source, then the notice), its number `rseq` at the other
    /// hub, in the start `nonce` names. -> posted (seq, replaced 1 when
    /// it changed anything).
    relay_post: struct { len: u64, rseq: u64, nonce: u64 },
    /// A relay's: the other hub's live numbers, `n` u64s in buf, and its
    /// change count read up to, in the start `nonce` names (another
    /// nonce than the one kept drops that node's rows first). -> done
    /// { n: the rows that went }.
    relay_sync: struct { nonce: u64, serial: u64, n: u64 },
    /// A relay's: the node is followed no more; its rows and its cursor
    /// go. -> done { n }.
    relay_forget: void,
    /// The issuer's: mint the door other nodes reach through the fabric
    /// (the link service publishes it). -> issued + cap.
    issue_door: void,
    /// The door's: an end for one node that follows this one, which
    /// reads what the export says. -> issued + cap; refused
    /// `not_exported` while nothing is.
    open: void,
    /// The issuer's: what the nodes that follow this one may read
    /// (lib/hub.zig `Export`: 0 nothing, 1 everyone's, 2 everything of
    /// this machine's). -> done { n: the mode }.
    set_export: struct { mode: u64 },
};
pub const HubResp = union(enum(u64)) {
    /// The machine notice's sequence number; `replaced` 1 when a key
    /// replaced one.
    posted: struct { seq: u64, replaced: u64 },
    /// The answer is in buf[0..len].
    data: struct { len: u64 },
    done: struct { n: u64 },
    /// This start's nonce, its change count, and the live rows this
    /// end may see.
    state: struct { nonce: u64, serial: u64, live: u64 },
    /// A subscription is attached.
    issued: void,
    /// A relay is attached; the cursor the hub keeps for its node.
    relay: struct { nonce: u64, serial: u64 },
    /// Not done, and why (lib/notice.zig `Refusal`, or lib/hub.zig's
    /// own beyond it).
    refused: struct { why: u64 },
};

/// The hub's link service (`hublink`, user/hublink.zig): reached by
/// name through the machine's init, which an administrator holds (the
/// serial console, an administrator's session, a system unit given its
/// init). It owns its settings (lib/hub.zig `LinkConf`): which nodes'
/// machine notices this machine follows, and what it exports. Every
/// client holds the same channel (init hands out one), so no buffer is
/// kept for a client: a list is written into the buffer that comes with
/// its request.
pub const HubLinkReq = union(enum(u64)) {
    /// Follow `node`'s machine notices, or change how: `flags` bit 0,
    /// its rows are for everyone here (else administrators only); bit
    /// 1, its critical notices stay critical (else normal). -> done
    /// { n: 1 when newly followed, 0 when changed }.
    follow: struct { node: u64, flags: u64 },
    /// Follow `node` no more: its rows leave this hub. -> done { n }.
    unfollow: struct { node: u64 },
    /// The followed nodes, each with how it is followed and its state
    /// (connected or not, the cursor, the rows here, the last error),
    /// and the export, as mshl data in the buffer that comes with the
    /// request (+ shm cap). -> data.
    list: void,
    /// What this machine exports: `mode` as lib/hub.zig `Export` (0
    /// nothing, 1 the notices for everyone, 2 for administrators too),
    /// or 3 to only ask. -> done { n: the mode now }.
    set_export: struct { mode: u64 },
};
pub const HubLinkResp = union(enum(u64)) {
    /// The answer is in buf[0..len].
    data: struct { len: u64 },
    done: struct { n: u64 },
    /// Not done, and why (lib/hub.zig `LinkRefusal`).
    refused: struct { why: u64 },
};

/// The log keeper's channel (`logkeep`). Init holds its boot channel
/// and asks `flush` on the way down: the keeper reads the log's newest
/// lines and writes them to the volume before it answers, so a restart
/// or a power-off keeps the lines up to its own request. The rest are
/// asked through its control endpoint (`logctl`, badged), which an
/// administrator's session is handed; asked on anything else they are
/// refused.
pub const LogKeepReq = union(enum(u64)) {
    flush: void,
    /// Delete a kept boot's files; `boot` 0 = every boot but this one.
    forget: struct { boot: u64 },
    /// New limits, kept in `limits.msh` and applied at once: `counts` is
    /// keep_boots | keep_days << 32; the sizes are in KB.
    set_limits: struct { counts: u64, max_total_kb: u64, max_boot_kb: u64 },
};
pub const LogKeepResp = union(enum(u64)) {
    /// Done (`forget`: `n` boots deleted).
    ok: struct { n: u64 },
    /// Nothing is kept this boot (no volume, or writing failed).
    none: void,
    /// Not on this channel, or not a boot the folder holds (this boot
    /// cannot be forgotten).
    refused: void,
};

/// What a device is, by virtio device id (the modern PCI device id minus
/// 0x1040). A device cap is handed over with its kind so the receiver
/// can file it without asking.
/// The virtio device types we drive, valued by their virtio device-type
/// number (modern PCI device id = 0x1040 + this) so pcisvc files a
/// function by `device_id - 0x1040`. The enum is SPARSE (gpu at 16,
/// input at 18), so a raw kind must be validated by enum membership
/// (`std.meta.intToEnum`), never `@enumFromInt` over a numeric range.
pub const DeviceKind = enum(u64) {
    none = 0,
    net = 1,
    blk = 2,
    console = 3,
    rng = 4,
    gpu = 16,
    input = 18,
    /// Not virtio and not on a PCI bus: a UART the platform describes
    /// (a PL011 from the devicetree), registered by the kernel and
    /// reached through the platform capability. One page of registers
    /// and an interrupt line; it cannot DMA.
    uart = 32,
    /// A hardware random number generator the platform describes (the
    /// Pi 5's RNG200): a page of registers, as `uart` is.
    hwrng = 33,
    /// An Ethernet controller of the Cadence GEM family the platform
    /// describes (the Raspberry Pi 5's, inside RP1).
    gem = 34,
    /// Broadcom's PCIe host controller (`brcm,bcm2712-pcie`): the
    /// Raspberry Pi 5's links to RP1 and to the external connector.
    /// Whoever holds it programs what the link's devices may reach.
    pcie_brcm = 35,
    /// RP1's clock block: what gates and divides the clocks of RP1's
    /// peripherals (the Ethernet controller's among them).
    rp1_clocks = 36,
    /// RP1's pin block: the function select, level and pad of each of
    /// its 54 pins (the 40-pin header's, and board lines such as the
    /// Ethernet PHY's reset).
    rp1_gpio = 37,
    /// The SoC's temperature sensor (the Raspberry Pi 5's, in its AVS
    /// monitor block): a page of registers, read only.
    thermal = 38,
    /// One of RP1's PWM blocks: four channels, and on the Pi 5 the
    /// cooling fan's speed as RP1 measures it.
    rp1_pwm = 39,
    /// The Raspberry Pi's mailbox to its firmware. The firmware reaches
    /// all of memory and takes addresses from this register: its holder
    /// is trusted as the kernel is.
    vc_mailbox = 40,
    /// A standard SD host controller with its card: the Pi's card slot,
    /// or a PCI function of that class.
    sdhci = 41,
    /// An NVMe controller (PCI class 0x0108) with its drive.
    nvme = 42,
    /// The Raspberry Pi 5 SoC's block of reset lines
    /// (`brcm,brcmstb-reset`): one owner, which hands out single lines.
    soc_reset = 43,
    /// The controller of the Pi 5's external PCIe link (the M.2 HAT's),
    /// a second instance of `pcie_brcm`'s kind of controller. Its link
    /// has no IOMMU: its driver sets the bridge's inbound window to the
    /// block the kernel keeps for that link's DMA (`dma_window`).
    pcie_ext = 44,
    /// The Raspberry Pi 5 SoC's message-interrupt block for the link
    /// RP1 is behind (`brcm,bcm2712-mip`): a write RP1 makes to its
    /// page becomes an interrupt line of the SoC's controller. Held
    /// by that link's driver.
    mip = 45,
    /// RP1's own registers for its interrupts: which of its sources
    /// send a message, and the acknowledging of one. Held by the
    /// driver of the link RP1 is behind.
    rp1_irqcfg = 46,
    /// RP1's MSI-X table (its first BAR): where each message is sent
    /// and what it says. Held by the driver of the link RP1 is behind.
    rp1_msix = 47,
    /// The Raspberry Pi 5 SoC's own pins' levels and directions
    /// (`brcm,brcmstb-gpio`): the Wi-Fi chip's power, among them.
    soc_gpio = 48,
    /// What each of those pins is connected to and how it is pulled
    /// (`brcm,bcm2712-pinctrl`), as laid out on the SoC's C0 stepping.
    soc_pinctrl = 49,
    /// The same block as the D0 stepping lays it out (another table).
    soc_pinctrl_d0 = 50,
    /// A standard SD host controller with a device soldered to it
    /// rather than a card slot: the Pi 5's second, which the Wi-Fi
    /// chip is on.
    sdio = 51,
    /// A USB host controller (xHCI): a PCI function of class 0x0c03,
    /// programming interface 0x30. Its one owner drives every port.
    xhci = 52,
    /// A frame buffer the machine's firmware shows on a monitor (the
    /// Raspberry Pi 5's): memory, not registers, and no interrupt.
    /// The word that goes with it is the address it was registered
    /// at, for its driver to hold against what the firmware says.
    framebuffer = 53,
    /// The Raspberry Pi 5's display compositor (BCM2712 HVS,
    /// `brcm,bcm2712-hvs`): its registers and the display-list memory
    /// above them. The firmware has it scanning out its own frame
    /// buffer when the kernel starts.
    hvs = 54,
    /// One of the Pi 5's two pixel valves (`brcm,bcm2712-pixelvalve0`
    /// and `1`, in that order): the timing generator between an HVS
    /// channel and an HDMI encoder. Its interrupt (the vertical blank,
    /// among its events) goes with it: the display driver binds it.
    pixelvalve = 55,
};

/// One past the highest virtio DeviceKind: pcisvc's range pre-filter for
/// virtio functions. Membership is what actually gates (intToEnum).
pub const virtio_kind_count = 19;

/// One past the highest DeviceKind value: what a per-kind table holds.
pub const device_kind_count = 56;

pub const BootReq = union(enum(u64)) {
    /// + cap attachment: what it is for; `kind` (DeviceKind) files a
    /// device cap, 0 otherwise.
    cap: struct { tag: u64, kind: u64 },
    /// Secret material at buf[off..off+len] of the `buf` cap (the
    /// program copies it out and zeroizes the buffer).
    secret: struct { off: u64, len: u64 },
    /// Non-secret setup bytes at buf[off..off+len] (a certificate, a
    /// config record); copied out, the buffer left as is.
    data: struct { off: u64, len: u64 },
    /// Up to 24 bytes of argument text.
    arg: struct { a: u64, b: u64, c: u64 },
    go: void,
    /// The partition the boot's arguments name as the system's
    /// (`root=<its GUID>`), as the 16 bytes a partition table holds.
    /// Root tells init; absent when the arguments name none.
    /// `flags` bit 0: the arguments also say `unattended` (the system
    /// volume's passphrase is to come from the boot archive).
    root_part: struct { lo: u64, hi: u64, flags: u64 },
    /// How much the program is to say in the log (LogLevel). Not sent
    /// for `info`, which is what a program assumes.
    log_level: struct { level: u64 },
    /// To init, from the boot's arguments: a unit or image named in
    /// `debug=a,b` (up to 24 bytes of its name; "all" for every one),
    /// once per name.
    debug_unit: struct { a: u64, b: u64, c: u64 },
    /// To init, from the boot's arguments: the name in `try=NAME` (up
    /// to 24 bytes), the trial a unit file marks `trial: NAME`. Init
    /// starts that unit only at a boot whose arguments are for it alone
    /// (`once`) and only once the standing ones are back on the disk.
    try_unit: struct { a: u64, b: u64, c: u64 },
    /// To init, from the boot's arguments: the display they choose
    /// (`display=NAME`, lib/bootflags: `firmware` or `flip`). A unit
    /// file's `display: NAME` is started only at a boot that chooses
    /// that display or names none. Not sent when the arguments name
    /// none.
    display_choice: struct { a: u64, b: u64, c: u64 },
    /// + cap: a shared buffer holding argument text that `arg` cannot
    /// carry (longer than 24 bytes, or more than one word): `len` bytes,
    /// words separated by NUL, the first the program's path argument.
    /// Never more than boot.max_arg. `flags` bit 0: the path is one a
    /// user named, in the caller's view (`run NAME PATH`), not a path in
    /// the boot archive (a unit's `script:`).
    arg_text: struct { len: u64, flags: u64 },
};

/// How much a program says in the log. It is told when it starts (the
/// boot's arguments, through init) and decides before it formats a
/// line: one below its level costs a comparison.
///   warn:  what went wrong or may be about to.
///   info:  that, and what it did. The default.
///   debug: that, and the measurements kept for whoever is working on
///          it — which it does not even gather otherwise.
pub const LogLevel = enum(u8) { warn = 0, info = 1, debug = 2 };

pub const BootResp = union(enum(u64)) {
    ok: void,
    refused: void,
};

/// The logging service protocol: 24 bytes of text packed into the words.
pub const LogMsg = union(enum(u64)) {
    text: struct { a: u64, b: u64, c: u64 },
};

/// One-time configuration a spawner sends a proxy before it starts serving:
/// the upstream channel cap rides as the attachment.
pub const ProxyCfg = union(enum(u64)) {
    upstream: void,
};

pub const ProxyCfgReply = union(enum(u64)) {
    ok: void,
};

/// The block service protocol. Data moves through a shared-memory buffer
/// the client grants once via setup; read/write name a sector run (count
/// 1..8, one virtio request) and an offset into that buffer. flush is a
/// durability barrier (virtio T_FLUSH); if the device did not offer the
/// flush feature it succeeds as a no-op and the driver logs the weakness.
///
/// A channel names a run of the disk's sectors, and sector 0 on it is
/// the run's first: the driver's own channel is the whole disk, and
/// `derive` makes a channel to part of the caller's run. The buffer,
/// the ring and its bells belong to the channel they were set up on,
/// so two programs never share one: a program that will do I/O beside
/// another holder of its channel derives its own first (all of its
/// run, if it wants no less).
pub const BlkReq = union(enum(u64)) {
    setup: void, // + shm cap attachment
    capacity: void,
    read: struct { sector: u64, off: u64, count: u64 },
    write: struct { sector: u64, off: u64, count: u64 },
    flush: void,
    /// Ring transport setup over the sync channel (one cap each):
    ring_setup: void, // + ring shm cap
    /// The reply attaches the notification the client rings after
    /// submitting. It is the driver's own, the same for every client:
    /// a thread is woken from recv by one notification, and a driver
    /// has several clients.
    ring_sq_bell: void,
    ring_cq_bell: void, // + notification the server rings after completing
    /// The reply attaches a channel to `count` sectors from `first` of
    /// the caller's run, and to nothing outside them. Refused
    /// (`io_err`) when that is not inside the run. When the last cap
    /// to it dies the driver forgets it.
    derive: struct { first: u64, count: u64 },
};

pub const blk_max_sectors: u64 = 64; // 32KB per request (one driver DMA slot)

pub const BlkResp = union(enum(u64)) {
    ok: void,
    capacity: struct { sectors: u64 },
    io_err: struct { code: u64 },
};

/// The display server's surface protocol (gpusvc). A client creates a
/// surface — a shared pixel buffer it draws XRGB into — and commits a
/// damage rect, at which the server copies that rectangle into the
/// scanout's framebuffer and flushes it to the host. Rects pack two u32
/// into a u64 (xy = x<<32 | y, wh = w<<32 | h) to fit the four-word ABI.
/// `create_surface` flag: cascade this window off any it would fully cover.
pub const gpu_place_cascade: u64 = 1;
/// Mask surface corners with shared.windowshape geometry (12 pixel radius).
pub const gpu_rounded: u64 = 8;
/// Recreate resident chrome without taking keyboard focus from an app.
pub const gpu_no_activate: u64 = 4;
/// Receive kind-6 pointer events in scanout coordinates, including hover.
/// A press captures the pointer until all buttons release. Moves coalesce
/// while busy; (0xffff, 0xffff) with no buttons clears hover on leave.
pub const gpu_pointer_tracking: u64 = 2;
/// create_surface flag: a dialog for the window that had focus when it was
/// created — it stays above that window (a raise of the owner re-raises
/// the dialog over it, and a dock restore of the owner focuses the dialog
/// instead), while other applications' windows can still come in front:
/// app-modal, the way a panel serves one window. Dialogs run in their own
/// process here (the chooser), so nothing else could tie them together.
pub const gpu_dialog: u64 = 16;
/// The surface never takes the focus — not on creation, not on a press:
/// a submenu beside a dropdown that keeps the keyboard, where a click
/// must not read as the dropdown losing it (the pointer still reaches
/// it). Implies `gpu_no_activate`.
pub const gpu_no_focus: u64 = 32;
/// A window title's bytes on the wire (`set_title`'s two words).
pub const window_title_bytes: usize = 16;
/// `set_strut`'s edges: the top (a bar) and the bottom (a dock).
pub const strut_top: u64 = 0;
pub const strut_bottom: u64 = 1;

pub const GpuReq = union(enum(u64)) {
    /// Owner publishes a menu profile and current action availability
    /// (a `custom` profile's items are published with `set_menu_item`
    /// first; this is the commit, and bumps the bar's token).
    set_menu: struct { surface: u64, profile: u64, enabled: u64 },
    /// Focused application's menu snapshot; titleless desktop chrome is
    /// ignored. Control capability only, like every read of another
    /// window's menus: a window cannot learn what the focused one shows.
    menu_info: void,
    /// Control capability registers the resident titleless bar for F10.
    menu_bar: struct { surface: u64 },
    menu_title: struct { token: u64 },
    /// Control-capability only. Tokens expire on app focus/lifecycle/state changes.
    menu_invoke: struct { token: u64, key: u64 },
    menu_restore: struct { token: u64 },
    output_info: void,
    output_mode: struct { index: u64 },
    /// Privileged output operations; preview reverts after 15 seconds.
    preview_mode: struct { wh: u64 },
    confirm_mode: void,
    revert_mode: void,

    /// A surface at `xy` (x<<32 | y on the scanout) of size `wh`. The
    /// reply carries the surface id and its size, and a shm cap the client
    /// maps and draws. Later surfaces stack above earlier ones. A
    /// full-scanout surface at (0,0) is the single-window case. `flags`:
    /// `gpu_place_cascade` asks the compositor to nudge the window off any
    /// it would land squarely on top of, returning the final origin in the
    /// reply's `xy` (movable app windows set it; menus/exact placements
    /// leave it 0). `gpu_pointer_tracking` opts into scanout pointer coordinates, hover, and capture.
    /// `gpu_rounded` opts into rounded composition and matching pointer hit testing.
    /// `gpu_no_activate` opens it behind the focus, `gpu_no_focus` keeps it
    /// unfocusable even by a press, `gpu_dialog` makes it a panel of the
    /// window focused as it opens. Other bits reserved, pass 0.
    create_surface: struct { xy: u64, wh: u64, flags: u64 = 0 },
    /// A surface's damage rect changed (`xy`/`wh` in surface-local
    /// coordinates); the compositor recomposites the scanout and flushes.
    commit: struct { surface: u64, xy: u64, wh: u64 },
    /// Release a surface and its buffer.
    destroy_surface: struct { surface: u64 },
    /// Reposition a surface (its owner only): `xy` packs the new top-left
    /// as `packPair(x, y)`, clamped to the scanout. The compositor
    /// repaints the vacated and the newly-covered area. A window's own
    /// runtime sends this as the user drags its titlebar. -> ok.
    move_surface: struct { surface: u64, xy: u64 },
    /// Name a surface (its owner only): `a`/`b` carry up to 16 bytes of a
    /// title (`strToWords`). The compositor keeps it so a window can be
    /// found again by name — the dock restores a minimized window by its
    /// title (`restore_titled`). Sent once, right after `create_surface`.
    /// -> ok.
    set_title: struct { surface: u64, a: u64, b: u64 },
    /// Show or hide a surface (its owner only): `visible` 0 hides it (it
    /// stops compositing and drops focus to the topmost visible surface,
    /// its buffer retained), non-zero shows it again. A window minimizes
    /// itself by hiding (the amber traffic-light); the dock restores it.
    /// -> ok.
    set_visible: struct { surface: u64, visible: u64 },
    /// Restore (show, raise, and focus) the surface whose title matches the
    /// 16 bytes in `a`/`b` (`strToWords`) — the dock sends this when its
    /// pill for an already-running app is clicked, so a minimized window
    /// comes back instead of the app relaunching. The owner is woken with a
    /// `kind` 3 restore event so it repaints. -> ok when one matched, else
    /// `gpu_err` (nothing by that title) so the dock launches instead.
    restore_titled: struct { a: u64, b: u64 },
    /// The dock's pill was clicked for a running window: hidden, it comes
    /// back as `restore_titled` would bring it; visible and focused, it
    /// hides (its owner hears a `kind` 5 and parks, as after the amber
    /// dot); visible behind others, it comes forward. -> ok, else
    /// `gpu_err` (nothing by that title).
    toggle_titled: struct { a: u64, b: u64 },
    /// Ask the window titled `a`/`b` to close: its owner receives the
    /// same `close_window` key the red dot or Cmd-W sends, through the
    /// menu-key slot, and decides for itself (an editor asks about unsaved
    /// work). The task manager's Quit, before Force Quit. Only the
    /// display-control badge may ask, and never of a trusted surface. ->
    /// ok, or `gpu_err` 14 (no such title), 22 (a key already queued),
    /// 25 (not the control badge, or a trusted surface).
    close_titled: struct { a: u64, b: u64 },
    /// The session's appearance (font scale, theme) just changed: wake
    /// every parked reader with a tick so chrome re-reads its metrics and
    /// re-declares its struts now, not on its next own tick — a window
    /// opening right after a scale change centres against fresh struts.
    /// Control badge only. -> ok.
    appearance_changed: void,
    /// Earn a uniquely-badged channel so several windows from different
    /// processes are told apart (their surfaces and input readers are keyed
    /// by badge). An ordinary GUI client registers once on start and drives
    /// the badged channel thereafter; the trusted login uses `attach_trusted`
    /// instead. -> registered + a badged channel cap.
    register: void,
    /// Block until the next input event, returned tagged with the surface
    /// that has focus — the compositor routes the keyboard to the
    /// focused window and handles focus-switch keys itself. (Needs the
    /// compositor to hold a keyboard; only the seat/focus profiles do.)
    /// A key is returned only to the client that owns the focused surface,
    /// so a keystroke meant for one window never leaks to another.
    next_input: void,
    /// Like `next_input`, but the reader also wants a periodic *tick*: if
    /// no real input arrives within `ms` (rounded to the 100ms timer), the
    /// compositor answers with a `kind` 2 event (arg 0) so a client can
    /// re-render on a clock — a live GUI without a busy-wait. The client
    /// re-issues it to keep ticking; `ms` 0 behaves as plain `next_input`.
    next_input_tick: struct { ms: u64 },
    /// Claim the trusted path by presenting the boot-provisioned trust
    /// token. On a match the reply is `trusted` + a badged channel the
    /// client drives instead of the shared display channel; surfaces made
    /// over it are the login surface (unspoofable focus indicator, keys
    /// isolated to it). A wrong or absent token is refused.
    attach_trusted: struct { token: u64 },
    /// Desktop chrome (over the seat's control endpoint only) reserves an
    /// edge of the output: `edge` 0 = top, 1 = bottom; `size` in pixels,
    /// 0 to release. The strut belongs to `surface` and goes with it.
    set_strut: struct { surface: u64, edge: u64, size: u64 },
    /// The work area between the struts: what a maximized or snapped
    /// window fills and where a new window is centred. -> `work`.
    work_area: void,
    /// The monitor's identity (EDID maker-product-serial, or the virtual
    /// seat's size when there is no EDID), so a resolution preference can
    /// be kept per monitor. -> `monitor`.
    output_monitor: void,
    /// Control capability only: the ground the compositor paints wherever
    /// no surface covers the scanout (0x00RRGGBB), so the desktop follows
    /// the session's theme. The top bar declares it with its strut.
    set_ground: struct { word: u64 },
    /// An application's own menus (the `custom` profile, shared/menus.zig):
    /// the owner publishes each menu slot's title (`meta` = packSlot(surface,
    /// slot), `a`/`b` 16 bytes; empty clears the slot) and each item
    /// (`meta` = packItemMeta with the surface; part 0 and 1 the label's
    /// 16-byte halves — part 1 only after a full part 0 — part 2 the
    /// shortcut hint, part 3 "every item from `index` on is unused"; the
    /// key must be 0 or the index's application key), then `set_menu`
    /// with the custom profile as the commit. The bar reads them back by
    /// token, control capability only: `menu_slot` (meta = packSlot(token,
    /// slot)) -> `menu_title`; `menu_item` (meta = packItemMeta with the
    /// token's low 32 bits in `surface`, index, part 0..2) -> `menu_item`.
    set_menu_title: struct { meta: u64, a: u64, b: u64 },
    set_menu_item: struct { meta: u64, a: u64, b: u64 },
    menu_slot: struct { meta: u64 },
    menu_item: struct { meta: u64 },
    /// Control-capability only: put the caller's titleless chrome
    /// surface in the TOP LAYER, above every window whatever is raised,
    /// never focused (a notice's banner). From an ordinary client it is
    /// refused (code 25), not quietly made an ordinary surface. While a
    /// trusted surface (the login form) is up, the top layer is not shown
    /// at all: nothing may cover or imitate it.
    top_layer: struct { surface: u64 },
    /// `surface` takes `old`'s place: its height in the stack, the focus
    /// if `old` held it, its dialog's tie (both the caller's). How a
    /// window that re-creates its surface for a new output size stays
    /// where it was: created with `gpu_no_activate`, put in the old one's
    /// place, the old one destroyed. A plain re-create lands on top with
    /// the focus, and an output change re-creates every window at once,
    /// so whichever came last took the front (the display drill's
    /// terminal over Settings' "Keep this display?", 2026-12-12).
    take_place: struct { surface: u64, old: u64 },
    /// Drop the input queued for the caller's surfaces and not yet read:
    /// the keys and the pointer's events that came while it was busy and
    /// held no reader. A window that drew itself busy (the sign-in
    /// form's "Checking…", 2026-12-13) asks it when the busy run is
    /// over, so what was typed into the busy window is not typed into
    /// the next attempt's field. The caller's own queue only: nothing
    /// queued for another client's surface, and no focus, restore or
    /// output news. -> `dropped`.
    drop_input: void,
    /// Answer the caller's own parked reader with a tick now, or its
    /// next read at once if it is busy: the caller has something new to
    /// draw that did not come as input — a web page's frame, committed
    /// by the page's thread while the window's thread waits here. Until
    /// 2026-12-15 such a frame waited for the window's next periodic
    /// tick (40 ms), and a scrolled page moved at a tick's pace. The
    /// caller's reader only (its badge): no other window is woken.
    /// -> ok.
    wake_reader: void,
    /// `on` 1: from now on the caller's keys come as `kind` 8 events,
    /// the whole key event word (`shared.keyboard.Event`): every press,
    /// repeat and release (a release goes to the surface that had the
    /// press), modifiers alone, a character beyond ASCII, a dead key
    /// pending. `on` 0, or never asked: `kind` 0, the legacy byte, as
    /// before the seat had a keyboard service. Per badge (a registered
    /// client's, or the trusted one's), for as long as its channel
    /// lives. -> ok.
    rich_keys: struct { on: u64 },
    /// Whether the seat's keyboard types: what the compositor knows of
    /// the keyboard service it reads (it is the one that sees it stop
    /// and takes it back when init starts it again). Any client may ask;
    /// the top bar does, to say so and post a notice. -> seat_keyboard.
    keyboard_seat: void,
};
pub const GpuResp = union(enum(u64)) {
    menu: struct { token: u64, profile: u64, enabled: u64 },
    menu_title: struct { a: u64, b: u64 },
    /// A custom menu item: `meta` = packItemMeta (menu, key, sub; `surface`
    /// 1 when the item is in use and 0 when not, index and part as asked),
    /// the text part in `a`/`b` (empty for an unused item).
    menu_item: struct { meta: u64, a: u64, b: u64 },
    output: struct { wh: u64, preferred: u64, seconds: u64 },
    mode: struct { wh: u64 },

    ok: void,
    /// + a shm cap attachment: the surface's pixel buffer. `xy` is the
    /// origin the compositor actually placed it at (`packPair(x, y)`) —
    /// usually what the client asked for, but nudged when it would have
    /// landed on top of another window (see `cascadePlace`), so the client
    /// adopts it for hit-testing and later moves.
    created: struct { surface: u64, wh: u64, xy: u64 },
    /// An input event delivered to a surface (a message payload is only
    /// three words, so the event packs into `arg`). `kind` 0 is a keystroke
    /// to the focused surface: `arg` is the character. `kind` 1 is a
    /// pointer event to the surface under the cursor: `arg` packs the
    /// surface-local position and button bitmask as `ptrArg(x, y, btn)`
    /// (`x`/`y` fit 16 bits each on this scanout, `btn` bit0 = left).
    /// Pointer events arrive on a button change or while a button is held
    /// (a drag), never on a bare move — a hovering cursor never wakes the
    /// client. `kind` 2 is a timer *tick* (arg 0): no input happened, the
    /// deadline from `next_input_tick` elapsed — the client re-renders.
    /// `kind` 3 is a *restore* (arg 0): the compositor un-minimized this
    /// surface (a `restore_titled` from the dock) — the client clears its
    /// minimized state and repaints.
    /// Kind 7 reports an output change; arg is the clamped window origin
    /// via packPair(x,y). Query output_info for the new dimensions.
    /// Kind 6 is opt-in tracked pointer input: ptrArg in scanout coordinates.
    /// Kind 8 is a key event to a client that asked for them
    /// (`rich_keys`): `arg` is the event word (`shared.keyboard.Event`).
    /// Such a client still gets kind 0 for a menu's keys.
    input: struct { surface: u64, kind: u64 = 0, arg: u64 = 0 },
    /// The trust token matched: + a badged channel cap the client uses in
    /// place of the shared display channel for all further requests.
    trusted: void,
    /// A `register` succeeded: + a uniquely-badged channel cap.
    registered: void,
    gpu_err: struct { code: u64 },
    /// The work area (work_area): xy and wh via packPair.
    work: struct { xy: u64, wh: u64 },
    /// The monitor id (output_monitor), a string in three words (strToWords).
    monitor: struct { a: u64, b: u64, c: u64 },
    /// `drop_input`: how many keys and pointer events were dropped.
    dropped: struct { keys: u64, pointer: u64 },
    /// `keyboard_seat`: `state` 0 no keyboard was given to this
    /// compositor, 1 it types, 2 stopped (the keyboard service does not
    /// answer); `attached` counts the keyboard services it has read from
    /// (1 at the start, one more each time it takes a new one: a
    /// return the asker may have slept through); `tag` the layout
    /// typing, as the secure strip shows it (up to 8 ASCII bytes).
    seat_keyboard: struct { state: u64, attached: u64, tag: u64 },
};

/// The system font service (fontsvc). A client attaches a request/response
/// buffer and maps the shared glyph atlas once, then `layout`s each string:
/// fontsvc shapes it, rasterizes any new glyphs into the atlas, and writes
/// the glyph run back into the buffer. Rendering stays client-side — the
/// client blits coverage from the atlas into its own surface with its own
/// colour — so fontsvc never draws and never learns anyone's pixels; it is
/// the one place fonts are parsed, rasterized, cached, and scaled.
pub const FontReq = union(enum(u64)) {
    /// The client's request/response buffer (a shm cap): the UTF-8 string
    /// goes in at buf[0..len], the glyph run comes back. Attached once.
    attach_buf: void,
    /// Hand back the shared glyph atlas (an 8-bit coverage bitmap the
    /// client maps read-only). Reply `atlas` + the cap.
    atlas: void,
    /// Lay out and rasterize buf[0..len] in `role` at `px` device pixels
    /// (0 = the role's effective size, scale already applied). fontsvc
    /// ensures each glyph is in the atlas and writes `count` FontGlyph
    /// records back into the buffer, in display order: the text is one
    /// bidi paragraph (`lib/bidi.zig`), its base direction in `role`'s
    /// bits 8-9 (`layoutRole`: 0 its first strong character, 1 left to
    /// right, 2 right to left; a client from before them sends 0), each
    /// level run shaped in its direction and placed left to right; a
    /// glyph's `level` and `flags` say how its run reads.
    layout: struct { role: u64, px: u64, len: u64 },
    /// The effective metrics for a role (its size after scaling, and the
    /// line height) — so a client can lay a column out before drawing.
    metrics: struct { role: u64 },
    /// Re-scan the filesystem fonts directory: a font dropped there since
    /// startup is registered without restarting the service. Reply `ok`.
    rescan: void,
    /// Apply a per-user settings layer: buf[0..len] holds the user's
    /// `font.msh` (an mshl data literal), which fontsvc merges over the
    /// system layer (lib/settings) and re-applies — so a session can push
    /// the logged-in user's scale/sizes/families to the shared service.
    /// `len` 0 reverts to the system layer alone (logout). Reply `ok`.
    reconfigure: struct { len: u64 },
    /// The effective appearance (theme + accessibility) from the settings
    /// layer, so a GUI client can resolve its palette from the same
    /// system/user layers that carry the font scale. Reply `appearance`.
    appearance: void,
    /// Ask for a channel badged with a fresh client id, so several GUI
    /// clients (windows) that share this service are told apart and each
    /// gets its own request buffer — without it their `attach_buf`s would
    /// trample one global buffer. Reply `registered` + the badged cap. An
    /// unregistered client keeps badge 0 (one shared slot, the single-client
    /// legacy: the terminal, a drill).
    register: void,
};

/// The appearance settings a GUI resolves its colour palette from — three
/// independent axes, so they compose (e.g. dark + high-contrast +
/// colourblind-safe). Carried in the same settings layer as the font
/// scale (conf/font.msh), served by fontsvc, packed into one word.
pub const Theme = enum(u8) { dark = 0, light = 1 };
pub const Contrast = enum(u8) { normal = 0, high = 1 };
pub const ColorMode = enum(u8) { default = 0, cb_safe = 1 };
/// Pack the effective appearance for fontsvc's `appearance` reply: the
/// theme/contrast/colours in bytes 0/1/2, and which of those axes the
/// system layer LOCKS (a user cannot override) in byte 3 — bit 0 theme,
/// bit 1 contrast, bit 2 colours — so a settings UI can render a locked
/// control as non-editable.
pub fn packAppearance(t: Theme, c: Contrast, m: ColorMode, locked: u64) u64 {
    return @as(u64, @intFromEnum(t)) | (@as(u64, @intFromEnum(c)) << 8) | (@as(u64, @intFromEnum(m)) << 16) | ((locked & 0x7) << 24);
}
pub fn apTheme(flags: u64) Theme {
    return if (flags & 0xff == @intFromEnum(Theme.light)) .light else .dark;
}
pub fn apContrast(flags: u64) Contrast {
    return if ((flags >> 8) & 0xff == @intFromEnum(Contrast.high)) .high else .normal;
}
pub fn apColors(flags: u64) ColorMode {
    return if ((flags >> 16) & 0xff == @intFromEnum(ColorMode.cb_safe)) .cb_safe else .default;
}
/// The locked-axes mask (bit 0 theme, 1 contrast, 2 colours).
pub fn apLocked(flags: u64) u64 {
    return (flags >> 24) & 0x7;
}

pub const FontResp = union(enum(u64)) {
    ok: void,
    /// + the atlas shm cap; `wh` = width<<32 | height (pixels).
    atlas: struct { wh: u64 },
    /// The glyph run is `count` FontGlyph records at buf[0..]; `pen` packs
    /// the total advance width<<32 | line height (device px).
    laid: struct { count: u64, pen: u64 },
    /// Role metrics (device px): the effective size, the line height, and
    /// the ascent (baseline offset from the top of a line).
    metrics: struct { px: u64, line: u64, ascent: u64 },
    /// The effective appearance, packed by `packAppearance`.
    appearance: struct { flags: u64 },
    /// `register`'s answer: a channel badged with a fresh client id is
    /// attached (the client uses it for every later request).
    registered: void,
    font_err: struct { code: u64 },
};

/// The locale service (localesvc): a client formats numbers/dates/money and
/// reads/sets the session's locale through it, so one shared choice drives
/// every text a session shows. Like fontsvc, a client `register`s for a
/// badged channel and attaches its own request/response buffer (strings —
/// the locale tag, a currency code, the formatted result — cross through
/// it, keyed by badge so concurrent clients do not trample one buffer).
pub const LocaleReq = union(enum(u64)) {
    /// A badged channel so several clients each get their own buffer.
    register: void,
    /// The client's request/response buffer (a shm cap). Attached once.
    attach_buf: void,
    /// Format a value and write the result back into the buffer. `arg` is
    /// the value — f64 bits (number/money) or an i64 (int); for date/time
    /// an instant to format (Unix seconds as an i64), 0 for now. `meta` packs the rest (a typed message holds only its tag
    /// plus three payload words, so the small fields share one):
    /// `kind` in bits 0..7 (0 number, 1 int, 2 money, 3 date, 4 time),
    /// `taglen` in bits 8..31 (the locale tag is `buf[0..taglen]`, empty =
    /// the session default), and `extra` in bits 32..63 — for money the
    /// currency-code length (it follows the tag in the buffer), for
    /// date/time the width (0 medium, 1 long). Reply `formatted` + the byte
    /// length, or `loc_err` (unknown locale / no clock).
    fmt: struct { arg: u64, meta: u64 },
    /// The known locales: the CLDR release then each tag, newline-joined,
    /// written into the buffer. Reply `formatted` + the length.
    locales: void,
    /// Set the session's default locale to `buf[0..taglen]` (empty reverts
    /// to the built-in default). Reply `ok` or `loc_err` for an unknown tag.
    set_default: struct { taglen: u64 },
    /// The current session default locale tag, into the buffer. Reply
    /// `formatted` + the length.
    get_default: void,
    /// The time zones there are, newline-joined into the buffer, as many
    /// as fit from the `from`th on; the first answer (from 0) begins
    /// with the database's release. Reply `formatted` + the length, 0
    /// when there are no more.
    zones: struct { from: u64 },
    /// Set the session's time zone to `buf[0..len]` (`America/Chicago`;
    /// empty reverts to UTC). Reply `ok`, or `loc_err` for a name the
    /// database does not have.
    set_zone: struct { len: u64 },
    /// What a calendar is labelled with, in the session's locale: the
    /// twelve months' names, then the seven days' short names from
    /// Sunday, then `0` or `1` for whether a week begins on Sunday or
    /// Monday there, one to a line, in the buffer. Reply `formatted`.
    names: void,
    /// The instant, as the session's zone has it. Reply `now`, with the
    /// zone's name and then what it calls this time of year (`CDT`),
    /// newline-joined, in the buffer.
    now: void,
    /// The same for another instant (Unix seconds, an i64's bits): its
    /// offset in the session's zone then, and what the zone called that
    /// time of year. Reply `now`. For showing a recorded time (the kept
    /// log's) the way the session reads its clock.
    at: struct { unix: u64 },
};
pub const LocaleResp = union(enum(u64)) {
    ok: void,
    /// A channel badged with a fresh client id is attached.
    registered: void,
    /// The result string is in the client buffer at [0..len].
    formatted: struct { len: u64 },
    loc_err: struct { code: u64 },
    /// Unix seconds; seconds east of UTC as an i64's bits; bit 0 of
    /// `flags` is summer time, the rest the length of what is in the
    /// buffer.
    now: struct { unix: u64, offset: u64, flags: u64 },
};

/// The system clipboard service (clipsvc). One shared text value; a client
/// `register`s for a badged channel and attaches its own byte buffer (the
/// same per-client-buffer model fontsvc and localesvc use), then `set`s
/// the clipboard from its buffer or `get`s the clipboard into it — so a
/// selection copied in one app pastes into another. Text only (bytes), no
/// interpretation; the value is capped and truncates rather than fails.
pub const ClipReq = union(enum(u64)) {
    /// -> registered (+ a uniquely-badged channel cap).
    register: void,
    /// + a shm cap: this client's request/response byte buffer.
    attach_buf: void,
    /// Copy buf[0..len] into the clipboard. -> ok.
    set: struct { len: u64 },
    /// Copy the clipboard into buf; -> data{len} (bytes at buf[0..len]).
    get: void,
};

pub const ClipResp = union(enum(u64)) {
    ok: void,
    /// A channel badged with a fresh client id is attached.
    registered: void,
    /// The clipboard is in the client buffer at [0..len].
    data: struct { len: u64 },
    clip_err: struct { code: u64 },
};

/// One laid-out glyph in the run fontsvc writes into the client buffer.
/// The client blits the `w`×`h` coverage rect at (`atlas_x`, `atlas_y`)
/// from the atlas to (origin_x + pen_x + left, baseline_y + top), blending
/// its own foreground by the coverage. `top` is the bitmap top edge as a
/// signed device-y offset from the baseline — negative for the usual case
/// of a glyph reaching above it. `cluster` is the byte offset in the
/// request's text of the first code point of the cluster the glyph draws
/// (glyphs of one cluster share it): what a caret or a hit test maps
/// x to and from once text is shaped (several code points one glyph, or
/// one several). A 20-byte record (align 4).
pub const FontGlyph = extern struct {
    pen_x: i32, // cumulative advance before this glyph, device px
    atlas_x: u16,
    atlas_y: u16,
    w: u16,
    h: u16,
    left: i16, // bitmap left edge, from the pen (the glyph's own x offset in it, so `pen_x` is the pen: at a cluster's first glyph, a caret stop)
    top: i16, // bitmap top edge from the baseline (negative = above; y offset in it)
    cluster: u16 = 0,
    /// The bidi level of the glyph's run (odd: right to left, its
    /// clusters falling along the run), so a client maps x to text on a
    /// line of both directions (`textrun.Visual`). Was padding: a client
    /// from before reads every glyph as left to right.
    level: u8 = 0,
    /// Bit 0: the paragraph reads right to left (a field aligns right).
    flags: u8 = 0,
};

/// A paragraph's base direction for `FontReq.layout`, in its role's bits 8-9.
pub const TextDir = enum(u2) { auto = 0, ltr = 1, rtl = 2 };
pub const glyph_flag_rtl: u8 = 1;
pub fn layoutRole(role: u64, dir: TextDir) u64 {
    return (role & 0xff) | (@as(u64, @intFromEnum(dir)) << 8);
}

/// The text roles a client asks for; fontsvc maps each to a family and a
/// base size, then applies the accessibility scale.
/// `display` is the large figures of a readout (the Calculator's answer),
/// in the title family.
pub const FontRole = enum(u64) { ui = 0, title = 1, mono = 2, display = 3 };

/// Pack/unpack a rect's two u32 halves into the u64 fields above.
pub fn packPair(a: u32, b: u32) u64 {
    return (@as(u64, a) << 32) | b;
}
pub fn unpackHi(v: u64) u32 {
    return @truncate(v >> 32);
}
pub fn unpackLo(v: u64) u32 {
    return @truncate(v);
}

/// Whether a queued move may be replaced without changing a transition.
pub fn pointerCanCoalesce(before: ?u32, tail: u32, incoming: u32) bool {
    if ((tail | incoming) & 0xff00 != 0) return false; // wheel deltas are never replaceable
    // The first frame of a button state is a transition, not a move. Its
    // position determines what was pressed and must never be overwritten.
    return if (before) |b| b == tail and tail == incoming else false;
}

test "pointer coalescing preserves press and release coordinates" {
    try std.testing.expect(!pointerCanCoalesce(null, 1, 1));
    try std.testing.expect(!pointerCanCoalesce(0, 1, 1));
    try std.testing.expect(pointerCanCoalesce(1, 1, 1));
    try std.testing.expect(!pointerCanCoalesce(1, 1, 0));
    try std.testing.expect(!pointerCanCoalesce(1, 0, 0));
    try std.testing.expect(pointerCanCoalesce(0, 0, 0));
}

/// Pack local (kind 1) or scanout (kind 6) coordinates and buttons:
/// x in bits 32..47, y in bits 16..31, buttons in bits 0..15.
/// Signed wheel steps share the high byte of the pointer button word.
/// The low byte remains held buttons; wheel data never acquires focus/capture.
pub fn ptrWheel(buttons: u64) i8 {
    return @bitCast(@as(u8, @truncate(buttons >> 8)));
}
pub fn ptrArg(x: u64, y: u64, btn: u64) u64 {
    return ((x & 0xffff) << 32) | ((y & 0xffff) << 16) | (btn & 0xffff);
}
pub fn ptrX(arg: u64) u64 {
    return (arg >> 32) & 0xffff;
}
pub fn ptrY(arg: u64) u64 {
    return (arg >> 16) & 0xffff;
}
pub fn ptrBtn(arg: u64) u64 {
    return arg & 0xffff;
}

pub const blk_sector_size: u64 = 512;

// ---------------------------------------------------------------- console
//
// The console service protocol (virtio-console driver): a raw byte pipe
// for one client. Bytes move through a shared buffer granted via setup;
// read blocks until at least one byte is available. Echo and line
// discipline belong to the client (msh).

pub const ConsReq = union(enum(u64)) {
    setup: void, // + shm cap: the byte buffer
    read: struct { max: u64 }, // -> bytes at buf[0..n]
    write: struct { len: u64 }, // <- bytes from buf[0..len]
    /// What has been typed, without waiting: -> n bytes at buf[0..n],
    /// and n may be 0. For a client that asks on more than one
    /// console at once (the system volume's passphrase): a `read`
    /// left waiting on one console cannot be taken back when the
    /// answer comes on another. A console that cannot answer so
    /// refuses.
    take: struct { max: u64 },
    /// The caller has asked what it had to ask and will not read
    /// again: what a console put up for it (the passphrase form on a
    /// screen) can come down. A console that put nothing up says ok
    /// or refuses; either way the caller is finished with it.
    done: void,
    /// Whether the window this console draws in has the keyboard focus
    /// now: -> n { n: 1 or 0 }. A console with no window of its own (a
    /// serial line, the full-screen seat) refuses. The shell asks when
    /// a long command ends, and posts a notice only when the person is
    /// not looking at the window.
    focused: void,
    /// + shm cap: the time zone the console writes the log's times in.
    /// The page holds, little-endian: u16 name length, the name,
    /// u32 data length, then the zone's data exactly as the time zone
    /// database holds it (shared/tz.zig's `Zone.data`), so the console
    /// asks `Zone.at` for each instant as the locale service does. A
    /// console that writes no log refuses. The sender is whoever holds
    /// the console; the serial line's shell sends the system's default
    /// zone (it belongs to no user).
    zone: struct { len: u64 },
};

pub const ConsResp = union(enum(u64)) {
    ok: void,
    n: struct { n: u64 },
    cons_err: struct { code: u64 },
};

/// A keyboard's driver (inputsvc in keyboard mode, usbhid's keyboards),
/// to the seat's keyboard service (keysvc, `raw` cap): the keys as the
/// device says them, nothing decided. One reader; the driver answers by
/// token, so `leds` may come while a `read` waits.
pub const KbdReq = union(enum(u64)) {
    /// + shm cap: where `read` puts the events.
    setup: void,
    /// Block until a key goes down or up; up to `max` events at buf as
    /// little-endian u32s: bits 0..15 the evdev code, bit 16 set for
    /// down (clear for up), bits 24..31 which keyboard of the driver's
    /// (0 for the only one; a USB driver numbers its devices). A device
    /// that goes away with keys held says they came up. -> `n`.
    read: struct { max: u64 },
    /// Light the lights: `mask` bit 0 Num Lock, 1 Caps Lock, 2 Scroll
    /// Lock (HID's order), on every keyboard of the driver's. -> ok, or
    /// `kbd_err` 4 when the device has no lights this driver can set.
    leds: struct { mask: u64 },
};
pub const KbdResp = union(enum(u64)) {
    ok: void,
    n: struct { n: u64 },
    kbd_err: struct { code: u64 },
};
/// A raw key event's fields (`KbdReq.read`).
pub fn kbdEvent(code: u16, down: bool, device: u8) u32 {
    return @as(u32, code) | @as(u32, @intFromBool(down)) << 16 | @as(u32, device) << 24;
}

/// The seat's keyboard service (keysvc), to the compositor (`keys`
/// cap): key events as `shared.keyboard.Event` words — the character a
/// layout made, the action a chord is bound to, the physical key, the
/// modifiers and the phase (press, repeat, release). One reader; keysvc
/// answers by token, so `focus` may come while a `read` waits.
pub const KeyReq = union(enum(u64)) {
    /// + shm cap: where `read` puts the words.
    setup: void,
    /// Block until there is an event; up to `max` 64-bit little-endian
    /// words at buf, oldest first. -> `n`.
    read: struct { max: u64 },
    /// The keyboard focus moved to another window: a pending dead key or
    /// Compose sequence is dropped, never finished there. `trusted` 1:
    /// the window is a trusted surface (the login, `passform`, the
    /// unlock screen), which gets layout-applied text and never
    /// composition: no Compose key until the focus leaves it. -> ok.
    focus: struct { trusted: u64 = 0 },
    /// What the seat types with now, for the secure strip a trusted
    /// surface wears: -> `state`.
    state: void,
};
pub const KeyResp = union(enum(u64)) {
    ok: void,
    n: struct { n: u64 },
    key_err: struct { code: u64 },
    /// `word`: the active layout's index in the list | the list's
    /// length << 8 | `key_flags_*` << 16 | the latched and locked
    /// modifiers (sticky keys, `Mods` bits) << 32 | the locked ones << 40.
    /// `name`: the active layout's xkb name, up to 8 bytes (`strToWords`'s
    /// first word); `label`: its label, up to 8 bytes.
    state: struct { word: u64, name: u64, label: u64 },
    /// One layout (`KeyCtlReq.layout_at`, `available_at`): its xkb name
    /// in `a`/`b` (16 bytes, `strToWords`), its label in `label`.
    layout: struct { a: u64, b: u64, label: u64 },
};
/// `KeyResp.state` flags.
pub const key_flag_sticky: u64 = 1;
pub const key_flag_slow: u64 = 2;
pub const key_flag_bounce: u64 = 4;
pub const key_flag_repeat_off: u64 = 8;

/// The seat keyboard service's control endpoint (`keyboard_control`): the
/// session's keyboard settings and which layout is typing. Held by the
/// session's settings, its top bar and its shell, as unit files give it;
/// never by an application. Every request is answered at once.
pub const KeyCtlReq = union(enum(u64)) {
    /// What the seat types with: -> `state` (as `KeyReq.state`).
    state: void,
    /// Layout `index` of the session's list: -> `layout`, or `key_err`.
    layout_at: struct { index: u64 },
    /// Layout `index` of every layout there is (the database's, in
    /// its order): -> `layout`, or `key_err` past the last.
    available_at: struct { index: u64 },
    /// Type with layout `index` of the list from now on (the top bar's
    /// menu). -> ok.
    select: struct { index: u64 },
    /// The session's layouts, by their index in the database: up to
    /// eight, one byte each in `list` (the first the low byte; 0xff
    /// ends it). The one typing stays when it is in the new list. -> ok,
    /// or `key_err` 2 (an index past the database's).
    set_layouts: struct { list: u64 },
    /// Repeat: `delay` ms before, `interval` ms between, `on` 0 for
    /// none. -> ok.
    set_repeat: struct { delay: u64, interval: u64, on: u64 },
    /// The Compose key: 0 none, else its evdev code (126 Right Meta,
    /// 127 Menu, 58 Caps Lock). -> ok, or `key_err` 2 for any other.
    set_compose: struct { code: u64 },
    /// The accessibility filters: `sticky` 1 for sticky keys, `slow` ms
    /// a key must be held to count (0: off), `bounce` ms a key's second
    /// press is ignored within (0: off). -> ok.
    set_filters: struct { sticky: u64, slow: u64, bounce: u64 },
    /// Back to the system's settings (a session ended). -> ok.
    revert: void,
};

/// The pointer service — inputsvc in pointer mode, driving a virtio-input
/// tablet (absolute coordinates). A `read` blocks until the next pointer
/// frame and returns the absolute position (0..32767 on each axis, the
/// tablet's range) and the button bitmask (bit0 left, bit1 right, bit2
/// middle). The compositor scales the position to the scanout and
/// hit-tests; keeping the raw device range here leaves inputsvc unaware of
/// the display geometry.
pub const PtrReq = union(enum(u64)) {
    read: void,
};

pub const PtrResp = union(enum(u64)) {
    moved: struct { x: u64, y: u64, buttons: u64 },
    ptr_err: struct { code: u64 },
};

// ---------------------------------------------------------------- entropy
//
// The kernel entropy pool (kernel/rng.zig) is a ChaCha8 fast-key-erasure
// CSPRNG seeded only through rng_seed; the userspace virtio-rng driver
// (user/rng.zig, device id 4) harvests hardware entropy and holds the
// entropy cap. getrandom serves at most rng_max_request bytes per call
// (a bound on time under the kernel lock, not a throughput limit), and
// refuses with bad_state until the first seed has landed.

pub const rng_max_request: u64 = 256;
pub const rng_min_seed: u64 = 32;

// ------------------------------------------------------------- filesystem
//
// The FS protocol. A filesystem *view* is a badged channel_b cap minted by
// the FS service: the badge selects server-side state {subtree root,
// read-only}, so per-process namespaces are pure capability topology —
// there is no way to name anything outside your view. Paths and file data
// travel through a per-view shared buffer (attach_buf); path resolution is
// strictly descending ("." and ".." are rejected).

/// View buffers are up to 8 pages (the shm ceiling); one read/write op
/// moves up to fs_max_io bytes through them. Bigger ops amortize the IPC
/// round trip AND let full 4K blocks skip the read-modify-write path.
pub const fs_buf_pages: u64 = 8;
pub const fs_max_io: u64 = fs_buf_pages * 4096;
/// A directory listing's bound (newline-separated names in the view
/// buffer). It was 2 KB until 2026-09-28, which the program store
/// passed long before: 44 images and their manifests per build, and a
/// desktop disk keeps every build's.
pub const fs_list_max: usize = 24 << 10;

pub const FsReq = union(enum(u64)) {
    /// + shm cap: this view's path/data buffer. (Badge 0's buffer, the
    /// volume key, and the disk arrive over the boot channel: BootReq
    /// `buf`, `secret` (32 bytes), `disk`.)
    attach_buf: void,
    /// create: 0 = open existing, 1 = create file (or open existing),
    /// 2 = create directory (ok if it exists), 3 = create file, O_EXCL
    open: struct { path_off: u64, path_len: u64, create: u64 },
    read: struct { fd: u64, off: u64, len: u64 }, // data lands in buf[0..n]
    write: struct { fd: u64, off: u64, len: u64 }, // data taken from buf[0..n]
    list: struct { path_off: u64, path_len: u64 }, // names -> buf, '\n'-separated
    /// Derive a narrower view (readOnlyView and friends); the reply is
    /// `view { badge }` with a freshly minted badged channel cap attached.
    /// `ro` is bits: `derive_ro`, and `derive_names` for a names-only
    /// view (its folder's listing and nothing else: no file opened, no
    /// deeper folder; read-only; and whatever it derives is the same).
    derive: struct { path_off: u64, path_len: u64, ro: u64 },
    /// Withdraw a view: from then on every call through it fails with
    /// bad_fd, whoever holds it. Allowed from the root view, or from the
    /// view that derived it. The slot is reused only once the holder's
    /// last cap dies (client_dead), so a stale cap can never alias a
    /// later view.
    revoke: struct { badge: u64 },
    /// Remove a file, symlink, or empty directory. Final symlinks are
    /// removed, never followed.
    delete: struct { path_off: u64, path_len: u64 },
    /// Atomic rename/move within one view; each word is off | len<<32.
    /// An existing target is replaced (directories only when empty).
    rename: struct { from: u64, to: u64 },
    truncate: struct { fd: u64, len: u64 },
    /// stat does not follow a final symlink.
    stat: struct { path_off: u64, path_len: u64 },
    /// Create a symlink; each word is off | len<<32. The target is stored
    /// verbatim and resolves relative to the link's containing directory.
    symlink: struct { path: u64, target: u64 },
    readlink: struct { path_off: u64, path_len: u64 }, // target -> buf
    /// Durability barrier: everything acknowledged is on disk on reply.
    sync: void,
    /// Volume stats (the `df` shape): free/total 4K blocks + encryption.
    statfs: void,
    close: struct { fd: u64 },
    /// How hard the volume compresses what is written from now on
    /// (`to`: FsCompression). Only through a read-write view of the
    /// whole volume. Nothing already stored changes.
    compression: struct { to: u64 },
    /// Store again, as they are, the bytes of `fd` from `off` for up
    /// to `len` (any length; the service does as much as one request
    /// should and says how far it got: 0 at the file's end). No bytes
    /// cross: what was stored under one compression setting is stored
    /// under the volume's present one.
    rewrite: struct { fd: u64, off: u64, len: u64 },
};

/// `FsReq.derive`'s `ro` bits.
pub const derive_ro: u64 = 1;
pub const derive_names: u64 = 2;

/// A volume's compression (mirrors mossfs.Compression).
pub const FsCompression = enum(u64) { normal = 0, fast = 1, off = 2 };

pub const FsResp = union(enum(u64)) {
    ok: void,
    /// derive's answer: the new view's badge (its name for `revoke`),
    /// with the view cap attached.
    view: struct { badge: u64 },
    num: struct { n: u64 },
    stat: struct { typ: u64, size: u64, mtime: u64 }, // typ: FsType
    // `flags`: bit 0 = the volume is encrypted, bit 1 = this view is
    // read-only, bits 2-3 = the volume's FsCompression. Packed into one word because a typed message carries only
    // its tag plus three payload words.
    /// `flags`: bit 0 encrypted, bit 1 this view cannot write, bits
    /// 2-3 the compression; from bit 8 up, the blocks the volume has
    /// in use. That is its own, whatever `free_blocks` says: a home's
    /// free space is never more than the volume its file is on has,
    /// so its size less its free space is not what it holds.
    statfs: struct { free_blocks: u64, total_blocks: u64, flags: u64 },
    fs_err: struct { code: u64 },
};

/// Object types as reported by stat (mirrors mossfs.ObjType).
pub const FsType = enum(u64) { file = 1, dir = 2, symlink = 3 };

pub const FsErr = enum(u64) {
    denied = 1, // read-only view
    not_found = 2,
    no_space = 3,
    bad_path = 4, // "..", absolute, malformed, or symlink loop
    bad_fd = 5,
    exists = 6,
    io = 7,
    not_empty = 8, // directory delete/replace target not empty
    bad_key = 9, // wrong or missing volume key
};

/// Boot filesystem archive ("MARC"): a flat sequence of
/// { path_len: u32 LE, data_len: u32 LE, path bytes, data bytes }.
pub const marc_magic = "MARC";

// ------------------------------------------------------------- networking
//
// The net service protocol. Like filesystems, network access is a badged
// view: the badge selects server-side filter state. An unrestricted view
// can derive filtered ones (allowlist of one destination, no listening) —
// allowlist-shaped network access as the sandbox idiom. Blocking ops are
// polled (would_block) so one serve loop handles every client; the async
// ring transport is the future home of real wakeups.
//
// Addressing is IPv6-native: every address is 128 bits, carried as two
// words (hi = bytes 0..8 big-endian, lo = bytes 8..16). IPv4 destinations
// are v4-mapped (::ffff:a.b.c.d) — the ABI has no IPv4-only path to
// depend on, and the stack speaks both families on the wire.

pub const NetReq = union(enum(u64)) {
    attach_buf: void, // + shm cap: payload buffer for this view
    tcp_listen: struct { port: u64 }, // family-agnostic
    tcp_connect: struct { ip_hi: u64, ip_lo: u64, port: u64 },
    tcp_status: struct { sock: u64 }, // -> num(TcpState)
    tcp_accept: struct { sock: u64 }, // -> num(new sock) | would_block
    /// Readiness without consuming anything: num(flags) with
    /// `poll_readable` (bytes wait), `poll_closed` (recv would say
    /// closed) and `poll_acceptable` (a listener has a connection to
    /// accept). What a server watching several sockets on one bell asks
    /// after a wake, to find which of them rang.
    tcp_poll: struct { sock: u64 },
    tcp_send: struct { sock: u64, len: u64 }, // data from buf[0..len]
    tcp_recv: struct { sock: u64, len: u64 }, // data into buf[0..n]
    tcp_close: struct { sock: u64 },
    /// ICMP echo (v6 or v4 by address); poll ping_check for replies seen.
    ping: struct { ip_hi: u64, ip_lo: u64 },
    ping_check: void, // -> num(replies received so far)
    /// Unrestricted views only: mint a filtered view allowing exactly one
    /// outbound destination (and no listening). Reply attaches the cap.
    derive: struct { ip_hi: u64, ip_lo: u64, port: u64 },
    /// Hand a connected socket to a fresh net view: its ownership moves
    /// to a new badge, and the reply attaches a channel cap to that view.
    /// Whoever holds the cap owns exactly this socket (by the same
    /// number) and nothing else — a socket crossing to another domain,
    /// the cap being the authority. The caller's view can no longer use
    /// the socket. The new owner re-`watch`es it for its own doorbell.
    handoff: struct { sock: u64 },
    /// + notification cap: the socket's doorbell. Signaled (bit 1) when
    /// it has news — data, a state change, a connection to accept — so a
    /// client can block in recv with the notification bound instead of
    /// polling. One bell per socket; dropped with the socket. A UDP
    /// socket (its number is udp_sock_base + slot) takes one too.
    watch: struct { sock: u64 },
    /// Datagrams. `udp_bind` takes a port (0: an ephemeral one) and
    /// answers num(sock), numbered from udp_sock_base; a filtered view
    /// may bind ephemerally only, and hears only from its allowed
    /// destination. `udp_send` sends buf[udp_hdr..udp_hdr+len] to the
    /// address at buf[0..16] (the view's allowlist judges it) and the
    /// port; `udp_recv` puts the source address at buf[0..16], its port
    /// big-endian at buf[16..18], and the datagram at buf[udp_hdr..],
    /// answering num(len) or would_block. `tcp_close` closes either kind.
    udp_bind: struct { port: u64 },
    udp_send: struct { sock: u64, port: u64, len: u64 },
    udp_recv: struct { sock: u64, len: u64 },
    /// Name resolution. `resolve` takes the name at buf[0..len] and
    /// answers num(lookup), numbered from lookup_base — a `watch` on it
    /// rings when the answer is in; `resolve_check` then answers
    /// would_block, num(n) with the n addresses at buf[0..16n] (the TTL
    /// in seconds big-endian at buf[16n..16n+4]), or an error
    /// (nxdomain, timeout, no_resolver); either answer frees the lookup.
    /// Any view may resolve: a name is a question, the address it
    /// yields is what the allowlist judges.
    resolve: struct { len: u64 },
    resolve_check: struct { lookup: u64 },
    /// Interfaces (2026-09-17). `iface_count` -> num(n): how many NICs
    /// the service drives. `iface_status { iface }` writes an IfaceStatus
    /// record into the view's buffer -> ok. `iface_configure { iface }`
    /// reads an IfaceConfig from the buffer and applies it live (static
    /// addresses, DHCP, or off) -> ok; `denied` unless the view is the
    /// control view, `bad` for a malformed record or no such interface.
    iface_count: void,
    iface_status: struct { iface: u64 },
    iface_configure: struct { iface: u64 },
    /// + notification cap: the view's doorbell for the interfaces,
    /// signaled (bit 1) when one of them changes — an address bound or
    /// lost, the link up or down. How a client learns the network is
    /// ready without asking again. One per view; dropped with it.
    iface_watch: void,
    /// Wi-Fi (2026-12-06), for the one wireless card the service
    /// drives; `bad` when it drives none. `wifi_status` writes a
    /// WifiStatus into the view's buffer -> ok. `wifi_networks` writes
    /// what the last scan found, a WifiNet each -> num(n | scanning <<
    /// 16): still looking while bit 16 is set. The rest are the
    /// control view's alone (`denied` otherwise): `wifi_scan` starts a
    /// scan -> ok; `wifi_join` joins the network whose name is at
    /// buf[0..ssid_len], with its key at buf[64..64+key_len] (32
    /// bytes, what the passphrase and the name make: the service is
    /// never shown a passphrase; 0: an open network), which the
    /// service wipes -> ok once the attempt has begun, its outcome in
    /// `wifi_status`; `wifi_leave` leaves and joins nothing by itself
    /// until the next `wifi_join`; `wifi_reload` has the service read
    /// the saved networks again (`conf/app/wifi.msh`, lib/wifinets.zig)
    /// -> num(how many), `bad` when it was given no view of them.
    wifi_status: void,
    wifi_networks: void,
    wifi_scan: void,
    wifi_join: struct { ssid_len: u64, key_len: u64 },
    wifi_leave: void,
    wifi_reload: void,
    /// How the card is being driven and what it has counted, as text
    /// in the view's buffer -> num(its length). Any view's.
    wifi_tally: void,
    /// Name resolution's resolvers (2026-12-17). `resolver_status`
    /// writes a ResolverStatus into the view's buffer -> ok: what is
    /// chosen and the resolvers asked now, any view's. `resolver_set`
    /// reads a ResolverStatus from the buffer (its `choice`, and its
    /// `custom` list for `.custom`) and puts it into effect at once ->
    /// ok; the control view's alone (`denied` otherwise), `bad` for a
    /// choice that is not one or a custom choice with no address.
    resolver_status: void,
    resolver_set: void,
};

/// Whose resolvers name resolution asks. `auto` is what a settings file
/// with no `resolver` key has always meant: its `resolvers` list first,
/// then each interface's (a lease's). Every other choice asks its own
/// resolvers and no others: when they do not answer, a name does not
/// resolve, and nothing quietly asks the network's resolver in their
/// place (a filtering resolver's protection is not to be lost to a
/// timeout).
pub const ResolverChoice = enum(u8) {
    auto = 0,
    /// The resolvers the interfaces' leases (or static settings) name.
    dhcp = 1,
    /// The settings' own list, alone.
    custom = 2,
    quad9 = 3,
    cloudflare_malware = 4,

    /// The word settings files and commands use.
    pub fn word(c: ResolverChoice) []const u8 {
        return switch (c) {
            .cloudflare_malware => "cloudflare-malware",
            else => @tagName(c),
        };
    }
    pub fn fromWord(w: []const u8) ?ResolverChoice {
        inline for (std.meta.fields(ResolverChoice)) |f| {
            const c: ResolverChoice = @enumFromInt(f.value);
            if (std.mem.eql(u8, w, c.word())) return c;
        }
        return null;
    }
};

/// A filtering resolver offered by name. Each blocks names its operator
/// knows to serve malware or phishing and validates DNSSEC; the
/// unfiltered and ECS variants of the same services are other
/// addresses and are not these. Queries go as plain DNS on port 53
/// from the network service; `dot_name` is the name the service's
/// certificate carries, for a DNS-over-TLS forwarder (`dotd`) pointed
/// at it.
pub const ResolverPreset = struct {
    choice: ResolverChoice,
    label: []const u8,
    /// IPv4 first: a v6 resolver behind a v4-only lease is silent.
    addrs: []const []const u8,
    dot_name: []const u8,
    /// How a blocked name comes back.
    blocks_as: []const u8,
};

pub const resolver_presets = [_]ResolverPreset{
    .{ .choice = .quad9, .label = "Quad9 (blocks malicious domains)", .addrs = &.{ "9.9.9.9", "149.112.112.112", "2620:fe::fe", "2620:fe::9" }, .dot_name = "dns.quad9.net", .blocks_as = "NXDOMAIN" },
    .{ .choice = .cloudflare_malware, .label = "Cloudflare for Families (blocks malware)", .addrs = &.{ "1.1.1.2", "1.0.0.2", "2606:4700:4700::1112", "2606:4700:4700::1002" }, .dot_name = "security.cloudflare-dns.com", .blocks_as = "0.0.0.0" },
};

pub fn resolverPreset(c: ResolverChoice) ?*const ResolverPreset {
    for (&resolver_presets) |*p| if (p.choice == c) return p;
    return null;
}

/// What `resolver_status` answers and `resolver_set` takes: the choice,
/// the settings' own list (for `custom`, and what `auto` asks first),
/// and — in a status — the resolvers asked now, in order.
pub const ResolverStatus = struct {
    choice: ResolverChoice = .auto,
    n_custom: u8 = 0,
    n_active: u8 = 0,
    custom: [4][16]u8 = @splat(@splat(0)),
    active: [4][16]u8 = @splat(@splat(0)),

    pub const size = 136;
    pub fn encode(r: *const ResolverStatus, out: *[size]u8) void {
        @memset(out, 0);
        out[0] = @intFromEnum(r.choice);
        out[1] = r.n_custom;
        out[2] = r.n_active;
        for (0..4) |i| @memcpy(out[8 + i * 16 .. 24 + i * 16], &r.custom[i]);
        for (0..4) |i| @memcpy(out[72 + i * 16 .. 88 + i * 16], &r.active[i]);
    }
    pub fn decode(b: *const [size]u8) ?ResolverStatus {
        var r: ResolverStatus = .{};
        r.choice = std.enums.fromInt(ResolverChoice, b[0]) orelse return null;
        if (b[1] > 4 or b[2] > 4) return null;
        r.n_custom = b[1];
        r.n_active = b[2];
        for (0..4) |i| @memcpy(&r.custom[i], b[8 + i * 16 .. 24 + i * 16]);
        for (0..4) |i| @memcpy(&r.active[i], b[72 + i * 16 .. 88 + i * 16]);
        return r;
    }
};

test "resolver records round-trip, and the presets parse" {
    var st: ResolverStatus = .{ .choice = .quad9, .n_active = 2 };
    st.active[0][15] = 9;
    var b: [ResolverStatus.size]u8 = undefined;
    st.encode(&b);
    try std.testing.expectEqual(st, ResolverStatus.decode(&b).?);
    b[0] = 99;
    try std.testing.expect(ResolverStatus.decode(&b) == null);
    for (resolver_presets) |p| for (p.addrs) |a| try std.testing.expect(parseAddr(a) != null);
    try std.testing.expect(ResolverChoice.fromWord("cloudflare-malware").? == .cloudflare_malware);
    try std.testing.expect(ResolverChoice.fromWord("cloudflare_malware") == null);
}

/// The wireless card's state, as `wifi_status` writes it. `state` and
/// `why` are lib/wifista.zig's State and Why.
pub const WifiStatus = struct {
    state: u8 = 0,
    why: u8 = 0,
    /// Whether the card came up at all; `stage` says how far, when not.
    present: bool = false,
    secured: bool = false,
    channel: u8 = 0,
    ssid_len: u8 = 0,
    ssid: [32]u8 = @splat(0),
    bssid: [6]u8 = @splat(0),
    mac: [6]u8 = @splat(0),
    /// The interface it is (`net1`).
    iface: u8 = 0,
    /// The joined network's channel width in MHz, and which 802.11 it
    /// is (1 a, 2 g, 3 n, 4 ac; 0 not known): as of the join.
    width_mhz: u8 = 0,
    standard: u8 = 0,
    /// The rate the card is sending at as this was asked, in half
    /// megabits a second; 0 when it does not say.
    rate_half_mbps: u16 = 0,

    pub const size = 56;
    pub fn encode(r: *const WifiStatus, out: *[size]u8) void {
        @memset(out, 0);
        out[0] = r.state;
        out[1] = r.why;
        out[2] = @intFromBool(r.present);
        out[3] = @intFromBool(r.secured);
        out[4] = r.channel;
        out[5] = r.ssid_len;
        out[6] = r.iface;
        out[7] = r.width_mhz;
        out[52] = r.standard;
        std.mem.writeInt(u16, out[54..56], r.rate_half_mbps, .little);
        @memcpy(out[8..40], &r.ssid);
        @memcpy(out[40..46], &r.bssid);
        @memcpy(out[46..52], &r.mac);
    }
    pub fn decode(b: *const [size]u8) WifiStatus {
        return .{
            .state = b[0],
            .why = b[1],
            .present = b[2] != 0,
            .secured = b[3] != 0,
            .channel = b[4],
            .ssid_len = @min(b[5], 32),
            .iface = b[6],
            .width_mhz = b[7],
            .standard = b[52],
            .rate_half_mbps = std.mem.readInt(u16, b[54..56], .little),
            .ssid = b[8..40].*,
            .bssid = b[40..46].*,
            .mac = b[46..52].*,
        };
    }
};

/// One network a scan found, as `wifi_networks` writes it. `security`:
/// 0 open, 1 WPA2 with a passphrase, 2 something this system does not do.
pub const WifiNet = struct {
    bssid: [6]u8 = @splat(0),
    ssid_len: u8 = 0,
    security: u8 = 0,
    channel: u8 = 0,
    rssi: i16 = 0,
    ssid: [32]u8 = @splat(0),

    pub const size = 44;
    pub fn encode(r: *const WifiNet, out: *[size]u8) void {
        @memset(out, 0);
        @memcpy(out[0..6], &r.bssid);
        out[6] = r.ssid_len;
        out[7] = r.security;
        out[8] = r.channel;
        std.mem.writeInt(i16, out[10..12], r.rssi, .little);
        @memcpy(out[12..44], &r.ssid);
    }
    pub fn decode(b: *const [size]u8) WifiNet {
        return .{
            .bssid = b[0..6].*,
            .ssid_len = @min(b[6], 32),
            .security = b[7],
            .channel = b[8],
            .rssi = std.mem.readInt(i16, b[10..12], .little),
            .ssid = b[12..44].*,
        };
    }
};

/// How an interface is addressed.
pub const IfaceMode = enum(u8) { static = 0, dhcp = 1, off = 2 };

/// What the network service says about one interface: a fixed record a
/// task manager or a settings page renders. Addresses are 16-byte
/// IPv6-shaped (IPv4 mapped), like the rest of the protocol.
pub const IfaceStatus = struct {
    name: [8]u8 = @splat(0), // "net0", NUL-padded
    mac: [6]u8 = @splat(0),
    /// bit 0 up (has an address), 1 link, 2 has a v4 gateway, 3 has a v6
    /// address, 4 has a v6 gateway, 5 the addresses came from DHCP.
    flags: u8 = 0,
    mode: IfaceMode = .off,
    prefix4: u8 = 0,
    prefix6: u8 = 0,
    n_resolvers: u8 = 0,
    dhcp_state: u8 = 0,
    ip4: u32 = 0,
    gw4: u32 = 0,
    ip6: [16]u8 = @splat(0),
    gw6: [16]u8 = @splat(0),
    resolvers: [4][16]u8 = @splat(@splat(0)),
    lease_s: u32 = 0,
    rx_frames: u64 = 0,
    tx_frames: u64 = 0,
    /// The time servers the lease names (DHCP option 42), v4, in the
    /// server's order; none when it names none or there is no lease.
    n_time_servers: u8 = 0,
    time_servers: [2]u32 = @splat(0),

    pub const size = 160;
    pub const flag_up: u8 = 1;
    pub const flag_link: u8 = 2;
    pub const flag_gw4: u8 = 4;
    pub const flag_ip6: u8 = 8;
    pub const flag_gw6: u8 = 16;
    pub const flag_leased: u8 = 32;

    pub fn encode(r: *const IfaceStatus, out: *[size]u8) void {
        @memset(out, 0);
        @memcpy(out[0..8], &r.name);
        @memcpy(out[8..14], &r.mac);
        out[14] = r.flags;
        out[15] = @intFromEnum(r.mode);
        out[16] = r.prefix4;
        out[17] = r.prefix6;
        out[18] = r.n_resolvers;
        out[19] = r.dhcp_state;
        std.mem.writeInt(u32, out[20..24], r.ip4, .little);
        std.mem.writeInt(u32, out[24..28], r.gw4, .little);
        @memcpy(out[28..44], &r.ip6);
        @memcpy(out[44..60], &r.gw6);
        for (0..4) |i| @memcpy(out[60 + i * 16 .. 76 + i * 16], &r.resolvers[i]);
        std.mem.writeInt(u32, out[124..128], r.lease_s, .little);
        std.mem.writeInt(u64, out[128..136], r.rx_frames, .little);
        std.mem.writeInt(u64, out[136..144], r.tx_frames, .little);
        out[144] = r.n_time_servers;
        std.mem.writeInt(u32, out[148..152], r.time_servers[0], .little);
        std.mem.writeInt(u32, out[152..156], r.time_servers[1], .little);
    }
    pub fn decode(b: *const [size]u8) IfaceStatus {
        var r: IfaceStatus = .{};
        r.name = b[0..8].*;
        r.mac = b[8..14].*;
        r.flags = b[14];
        r.mode = std.enums.fromInt(IfaceMode, b[15]) orelse .off;
        r.prefix4 = b[16];
        r.prefix6 = b[17];
        r.n_resolvers = b[18];
        r.dhcp_state = b[19];
        r.ip4 = std.mem.readInt(u32, b[20..24], .little);
        r.gw4 = std.mem.readInt(u32, b[24..28], .little);
        r.ip6 = b[28..44].*;
        r.gw6 = b[44..60].*;
        for (0..4) |i| @memcpy(&r.resolvers[i], b[60 + i * 16 .. 76 + i * 16]);
        r.lease_s = std.mem.readInt(u32, b[124..128], .little);
        r.rx_frames = std.mem.readInt(u64, b[128..136], .little);
        r.tx_frames = std.mem.readInt(u64, b[136..144], .little);
        r.n_time_servers = @min(b[144], 2);
        r.time_servers[0] = std.mem.readInt(u32, b[148..152], .little);
        r.time_servers[1] = std.mem.readInt(u32, b[152..156], .little);
        return r;
    }
    pub fn nameSlice(r: *const IfaceStatus) []const u8 {
        return std.mem.sliceTo(&r.name, 0);
    }
};

/// What a settings page asks of an interface.
pub const IfaceConfig = struct {
    mode: IfaceMode = .off,
    prefix4: u8 = 0,
    prefix6: u8 = 0,
    n_resolvers: u8 = 0,
    ip4: u32 = 0,
    gw4: u32 = 0,
    ip6: [16]u8 = @splat(0),
    gw6: [16]u8 = @splat(0),
    resolvers: [4][16]u8 = @splat(@splat(0)),

    pub const size = 112;

    pub fn encode(r: *const IfaceConfig, out: *[size]u8) void {
        @memset(out, 0);
        out[0] = @intFromEnum(r.mode);
        out[1] = r.prefix4;
        out[2] = r.prefix6;
        out[3] = r.n_resolvers;
        std.mem.writeInt(u32, out[4..8], r.ip4, .little);
        std.mem.writeInt(u32, out[8..12], r.gw4, .little);
        @memcpy(out[12..28], &r.ip6);
        @memcpy(out[28..44], &r.gw6);
        for (0..4) |i| @memcpy(out[44 + i * 16 .. 60 + i * 16], &r.resolvers[i]);
    }
    pub fn decode(b: *const [size]u8) ?IfaceConfig {
        var r: IfaceConfig = .{};
        r.mode = std.enums.fromInt(IfaceMode, b[0]) orelse return null;
        r.prefix4 = b[1];
        r.prefix6 = b[2];
        r.n_resolvers = b[3];
        if (r.prefix4 > 32 or r.prefix6 > 128 or r.n_resolvers > 4) return null;
        r.ip4 = std.mem.readInt(u32, b[4..8], .little);
        r.gw4 = std.mem.readInt(u32, b[8..12], .little);
        r.ip6 = b[12..28].*;
        r.gw6 = b[28..44].*;
        for (0..4) |i| @memcpy(&r.resolvers[i], b[44 + i * 16 .. 60 + i * 16]);
        return r;
    }
};

test "interface records round-trip" {
    var st: IfaceStatus = .{ .flags = IfaceStatus.flag_up | IfaceStatus.flag_gw4, .mode = .static, .prefix4 = 24, .n_resolvers = 1, .ip4 = 0x0a00_020f, .gw4 = 0x0a00_0202, .lease_s = 3600, .rx_frames = 7, .tx_frames = 9 };
    @memcpy(st.name[0..4], "net0");
    st.mac = .{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 };
    st.resolvers[0][15] = 1;
    var sb: [IfaceStatus.size]u8 = undefined;
    st.encode(&sb);
    const sd = IfaceStatus.decode(&sb);
    try std.testing.expectEqualStrings("net0", sd.nameSlice());
    try std.testing.expectEqual(st, sd);
    const cf: IfaceConfig = .{ .mode = .dhcp, .prefix4 = 16, .ip4 = 1, .gw4 = 2 };
    var cb: [IfaceConfig.size]u8 = undefined;
    cf.encode(&cb);
    try std.testing.expectEqual(cf, IfaceConfig.decode(&cb).?);
    cb[1] = 40; // an impossible prefix is refused
    try std.testing.expect(IfaceConfig.decode(&cb) == null);
}

/// The calendar: Unix time to dates and back, ISO and HTTP text.
/// `SessReq.add_user`'s policy word.
pub fn userPolicy(admin: bool, disk_kb: u64) u64 {
    return (disk_kb & ~(@as(u64, 1) << 63)) | (@as(u64, @intFromBool(admin)) << 63);
}

pub const sizes = @import("size.zig");
pub const civil = @import("civil.zig");
pub const tz = @import("tz.zig");
pub const keptring = @import("keptring.zig");
pub const sdident = @import("sdident.zig");
pub const busgate = @import("busgate.zig");
/// The 8x16 console font (printable ASCII), shared by the kernel's
/// framebuffer console and the userspace terminal.
pub const font8x16 = @import("font8x16.zig");

/// Lookups are numbered from here.
pub const lookup_base: u64 = 2000;
/// The most addresses one lookup answers.
pub const resolve_max: u64 = 8;

/// Where a UDP datagram's bytes start in the view buffer, after the
/// address and port of its peer.
pub const udp_hdr: u64 = 32;
/// The largest datagram sent or delivered (an IPv6 MTU's worth).
pub const udp_max: u64 = 1452;
/// UDP sockets are numbered from here, so one `watch`/`close` serves both kinds.
pub const udp_sock_base: u64 = 1000;

/// v4-mapped IPv6 words for an IPv4 address given as 0xAABBCCDD.
pub fn v4Words(ip: u32) [2]u64 {
    return .{ 0, 0x0000_ffff_0000_0000 | @as(u64, ip) };
}

/// The most a tcp_send queues at once (it is all or would_block) and
/// the most a tcp_recv returns: a whole bulk-transport buffer, so a
/// remote home's read-ahead window crosses in one exchange. A view's
/// buffer is net_buf_pages (attach that many).
pub const net_buf_pages: u64 = 8;
pub const net_max_send: u64 = net_buf_pages * 4096;
pub const net_max_recv: u64 = net_buf_pages * 4096;

pub const NetResp = union(enum(u64)) {
    ok: void,
    num: struct { n: u64 },
    net_err: struct { code: u64 },
};

/// `tcp_poll`'s answer bits.
pub const poll_readable: u64 = 1;
pub const poll_closed: u64 = 2;
pub const poll_acceptable: u64 = 4;

pub const NetErr = enum(u64) {
    would_block = 1,
    denied = 2,
    refused = 3,
    closed = 4,
    bad = 5,
    no_space = 6,
    /// Resolution: the name does not exist (or has no address), no
    /// resolver answered, no resolver is configured.
    nxdomain = 7,
    timeout = 8,
    no_resolver = 9,
    /// Resolution: the resolver refused the name by its filter — said
    /// in the answer (an extended DNS error, RFC 8914: Blocked,
    /// Censored, Filtered or Prohibited) or by an answer of only
    /// 0.0.0.0 / ::. A filter that answers a plain NXDOMAIN (Quad9)
    /// cannot be told from a name that does not exist: that is
    /// `nxdomain`.
    blocked = 10,
};

pub const TcpState = enum(u64) {
    closed = 0,
    listen = 1,
    syn_sent = 2,
    syn_rcvd = 3,
    established = 4,
    close_wait = 5,
};

// -------------------------------------------------------- remote stages
//
// A script as a remote service: mshrun spawned by the fabric (arg 1)
// serves this on its channel. The client attaches a buffer (which the
// fabric proxies as a session buffer), writes the script text and the
// pipeline input as a data literal into it, and asks for `run`; the
// value comes back as a data literal in the same buffer.
pub const RunReq = union(enum(u64)) {
    attach_buf: void, // + shm cap
    /// buf[0..script_len] is the script; buf[script_len..+input_len] the
    /// input as a data literal (0 = no input, $in is nothing).
    run: struct { script_len: u64, input_len: u64 },
};

pub const RunResp = union(enum(u64)) {
    ok: void,
    /// The value as a data literal at buf[0..len] (0 = nothing).
    value: struct { len: u64 },
    /// The error message at buf[0..len].
    failed: struct { len: u64 },
    refused: void,
};

/// A worker (a `spawn`ed mshrun serving a typed channel): the buffer is
/// attached once, the handler's source set once, then each `call` sends
/// a request (a data literal in the buffer) and gets the handler's value
/// back the same way. Unlike the remote stage, the worker loops — it
/// answers many calls and lives until the channel closes.
pub const WorkReq = union(enum(u64)) {
    attach_buf: void, // + shm cap
    /// + a filesystem view cap: the handler's fs commands work on it. The
    /// caller derives a fresh view (the worker's own badge) from its own,
    /// so the worker is its agent without sharing a view buffer. Optional,
    /// set once, before the handler.
    attach_view: void,
    /// + a network view cap (a socket handed off to this worker): the
    /// worker's net commands work on it. Set before `serve`.
    attach_net: void,
    /// Run the handler with `$in` a `socket` for the handed-off socket
    /// `idx` on the attached net view (not a data literal): a worker
    /// serving a connection. The reply is the handler's value, as `call`.
    serve: struct { idx: u64 },
    /// + a notification cap: the doorbell the worker rings (with bit
    /// 1<<`bit`) each time a `dispatch` finishes, so the caller can wait
    /// on the first of many to complete (`race`). Optional, set once.
    attach_bell: struct { bit: u64 },
    /// The handler function's source at buf[0..len]; set once, first.
    handler: struct { len: u64 },
    /// The request (the handler's `$in`) as a data literal at buf[0..len]
    /// (0 = nothing). Synchronous: the reply carries the value.
    call: struct { len: u64 },
    /// Async dispatch: the request at buf[0..len]. The worker replies `.ok`
    /// AT ONCE (before running the handler), so the caller does not block
    /// on the work — the worker then computes and stashes the result for
    /// the next `collect`. Two workers dispatched before either is
    /// collected run in parallel. Refused if a result is already stashed.
    dispatch: struct { len: u64 },
    /// Join a started worker: reply the stashed result (`value`/`failed`,
    /// the data in the buffer), or `refused` if none is pending.
    collect: void,
};
pub const WorkResp = union(enum(u64)) {
    ok: void,
    /// The handler's value as a data literal at buf[0..len] (0 = nothing).
    value: struct { len: u64 },
    /// The handler's error message at buf[0..len].
    failed: struct { len: u64 },
    refused: void,
};

// ---------------------------------------------------------------- fabric
//
// The multi-node fabric: init at a larger radius. Each node runs a fabric
// service; peers speak a VERSIONED wire protocol over TCP (frames:
// [len u16][type u8][ver u8][payload], little-endian). A remote channel is
// a badged cap on the local fabric service — calls forward as call_req
// frames and come back as call_resp, so remote services look exactly like
// local ones to their callers. Cluster nodes use static addressing:
// node N is 10.77.0.N / fdcc::N.

pub const fabric_port: u64 = 7100;
pub const fabric_ver: u8 = 7; // v7: cross-node signals (fw_notify); v6: bulk transport (session buffers); v5: published services; v4: per-node identities

/// set_identity record: [identity seed 32][cluster key 32]; set_cert
/// then delivers the fab_cert_len certificate (lib/fabcert.zig layout).
pub const fab_identity_len: u64 = 32 + 32;
pub const fab_cert_len: u64 = 112;
pub const fab_rev_len: u64 = 72;
/// Certificate authorization flags (mirrored in lib/fabcert.zig).
pub const fab_flag_gossip: u64 = 1 << 0;
pub const fab_flag_spawn: u64 = 1 << 1;

pub fn nodeIp4(node: u64) u32 {
    return 0x0A4D_0000 | @as(u32, @intCast(node));
}

/// Local control protocol for the fabric service (badge 0). Badged calls
/// are not FabReq: their words forward verbatim to the remote peer.
/// Boot (BootReq): `buf` (staging buffer), `secret` = fab_identity_len
/// bytes {identity seed 32, cluster key 32}, and `net` (a network view).
/// Certification is then the service-level setup: identity_key hands
/// the PUBLIC key back for the root of trust to sign, set_cert installs
/// the certificate — it can only exist after the key does — and the
/// fabric opens the network at that point and not before (fail-closed).
pub const FabReq = union(enum(u64)) {
    /// Badge-0 only: leave this node's identity public key at buf[0..32]
    /// for the root of trust to certify. -> num{32}.
    identity_key: void,
    poll: void, // pump TCP + heartbeats (the driver's tick keeps it breathing)
    /// Join the fabric: dial this seed; membership gossip does the rest.
    connect_peer: struct { node: u64 },
    /// node 0 = placement: the least-loaded live member is chosen.
    remote_spawn: struct { node: u64, image: u64, arg: u64 },
    /// Reach a durable service UNIT on `node` through its init, by NAME
    /// (two words, up to 16 bytes): the peer starts and supervises it,
    /// and hands a channel back — `dial NODE NAME`, transparent
    /// clustering. -> found { node } + a remote-channel cap.
    remote_connect: struct { node: u64, a: u64, b: u64 },
    attach_buf: void, // + shm cap: buffer for members listings (clients)
    /// Badge-0 only, once: the fab_cert_len certificate the root issued
    /// for this node. Verified under the cluster key and checked to name
    /// this node and this identity key — refused here rather than at the
    /// first handshake. Accepting it opens the network.
    set_cert: struct { off: u64, len: u64 },
    /// Badge-0 only: a fab_rev_len revocation record signed by the root
    /// of trust, in the attached buffer. Verified, applied (matching live
    /// peers are dropped), and gossiped to every peer.
    revoke: struct { off: u64, len: u64 },
    /// Fill the attached buffer with fab_member_size-byte records
    /// {node u16, up u8, self u8, free_mb u16, pad u16}; reply num{n}.
    members: void,
    /// num{the most wire exchanges this node has had in flight at once}.
    stats: void,
    /// + channel_b cap: offer that channel to the pool under a NAME (two
    /// words, up to 16 bytes), so any member can `lookup` it here by that
    /// name. Local (unbadged) callers only.
    publish: struct { a: u64, b: u64 },
    /// A channel to the service `node` published under that NAME (two
    /// words): the reply is `found { node }` with a remote-channel cap
    /// (a local copy of the export when node is this node).
    lookup: struct { node: u64, a: u64, b: u64 },
    /// + a notification cap: publish it to the pool under a NAME (two
    /// words) as a *signal* export, so a peer can `signal` it by name and
    /// ring the notification this node waits on. Local (unbadged) only.
    publish_signal: struct { a: u64, b: u64 },
    /// Ring the signal a peer published under NAME (two words): send a
    /// one-way `fw_notify` to `node` carrying `bits`. `node_bits` packs the
    /// node (low 16) and the 48-bit bits (high 48). Reply `ok` once the
    /// frame is sent (the peer is a reachable member), else `fab_err`.
    signal: struct { a: u64, b: u64, node_bits: u64 },
    /// This node's live view of one member: reply `num{n}` with
    /// n = 0 unknown (never heard of), 1 down, 2 up. A race-free
    /// single-word query (no shared listing buffer) — dnsd resolves
    /// `nodeN.moss.test` from it, so cluster names track membership.
    member_state: struct { node: u64 },
};

/// Pack a node id (u16) and 48-bit signal bits into one word for
/// `FabReq.signal`; the fabric surface's `signal NODE NAME BITS` is
/// limited to 48-bit bits because they ride packed with the node.
pub fn packNodeBits(node: u64, bits: u64) u64 {
    return (node & 0xffff) | ((bits & 0xffff_ffff_ffff) << 16);
}
pub fn nbNode(nb: u64) u64 {
    return nb & 0xffff;
}
pub fn nbBits(nb: u64) u64 {
    return (nb >> 16) & 0xffff_ffff_ffff;
}

pub const FabResp = union(enum(u64)) {
    ok: void,
    spawned: struct { node: u64 }, // + remote-channel cap; node = where
    found: struct { node: u64 }, // + remote-channel cap to a published service
    num: struct { n: u64 },
    fab_err: struct { code: u64 },
};

pub const fab_member_size: usize = 8;

pub const FabErr = enum(u64) {
    no_peer = 1,
    timeout = 2,
    disconnected = 3,
    refused = 4,
    no_space = 5,
    no_identity = 6, // fail-closed: no identity/certificate was staged
    no_entropy = 7, // fail-closed: the kernel pool is unseeded (no rngd)
    denied = 8, // the peer's certificate does not authorize the request
};

/// The root of trust (fabric role 3, "fabroot"): the one holder of the
/// cluster's root signing key. Boot: `buf` + `secret` (the 32-byte root
/// seed). Orchestration then asks it for the cluster key, node
/// certificates, and revocations; fabsvc never sees the root key.
/// Replies are FabResp; byte artifacts land at buf[0].
pub const RootReq = union(enum(u64)) {
    cluster_key: void, // -> 32 bytes at buf[0]; num{32}
    /// Certificate for `node`, whose identity PUBLIC key sits at
    /// buf[0..32] (the root never sees a node's secret): flags_serial =
    /// flags | serial << 8, image_mask = images the holder may request.
    /// -> fab_cert_len bytes at buf[0].
    issue: struct { node: u64, flags_serial: u64, image_mask: u64 },
    /// Revocation record: certs of `node` below min_serial are refused.
    revoke: struct { node: u64, min_serial: u64 }, // -> fab_rev_len bytes
};

/// Badged-session error reply sentinel: word0 = this, word1 = FabErr code.
/// (No sane protocol tag collides with it.)
pub const fabric_err_sentinel: u64 = 0xffff_ffff_ffff_ffff;

// Wire frame types.
pub const fw_hello: u8 = 1;
pub const fw_hello_ack: u8 = 2;
pub const fw_spawn_req: u8 = 3;
pub const fw_spawn_ack: u8 = 4;
// Remote calls: [export u32][seq u32][4 x u64][export-of-attached-cap u32]
// and [seq u32][ok u8][4 x u64][export-of-reply-cap u32]. An EXPORT is a
// channel a node has made reachable by its peers under a small id (a
// remotely spawned child's channel, or any channel cap a caller attached
// to a call or a server attached to a reply); the other side binds a
// badged session to (node, export) and hands out the badge as an
// ordinary channel cap. That is cap transfer across the wire: a channel
// that crosses the network is a slower channel, in both directions. Many
// exchanges may be in flight per link; seq matches responses.
pub const fw_call_req: u8 = 5;
pub const fw_call_resp: u8 = 6;
// v2+: membership + liveness frames.
pub const fw_ping: u8 = 7; // [free_mb u16] heartbeat + load advertisement
pub const fw_pong: u8 = 8; // [free_mb u16]
pub const fw_member_up: u8 = 9; // [node u16]
pub const fw_member_down: u8 = 10; // [node u16]
// v4: per-node identities. Each node holds an Ed25519 identity key and a
// certificate signed by the cluster's root of trust (lib/fabcert.zig:
// node id, identity key, authorization flags + image mask, serial). The
// handshake is a signed ephemeral Diffie-Hellman — no shared secret
// exists anywhere:
//   dialer   -> fw_hello     [node u16][nonce 16][eph X25519 pk 32][cert 112]
//   acceptor -> fw_hello_ack [node u16][nonce 16][eph pk 32][cert 112]
//                            [sig64: identity key over the "ack" transcript]
//   dialer   -> fw_auth      [sig64: identity key over the "auth" transcript]
// Each side verifies the peer's certificate under the cluster key (node
// id must match the claim; serial must clear any revocation it knows),
// then the transcript signature under the certified identity key. The
// transcript covers the wire version, both node ids, nonces, ephemeral
// keys, and certificates, so downgrade or substitution breaks the
// signature. HKDF(X25519 shared secret, both nonces) derives per-
// direction AEGIS-128L session keys (forward secrecy: identity keys only
// sign) and EVERY subsequent frame travels as fw_sealed [ciphertext of a
// whole inner frame][tag 16] with counter nonces (TCP orders the stream).
// Membership gossip rides a sealed fw_members frame [free_mb u16][n u8]
// [{node u16, up u8} x n] and is believed only from peers whose cert
// carries the gossip flag; spawn requests need the spawn flag and the
// image bit. fw_revoke carries a root-signed revocation record (72
// bytes); it is verified, applied, and re-gossiped once.
pub const fw_auth: u8 = 11;
pub const fw_sealed: u8 = 12;
pub const fw_members: u8 = 13;
pub const fw_revoke: u8 = 14;
/// Published services: lookup_req [service u16][req u32] -> lookup_ack
/// [req u32][export u32][code u8] (1 = found, 0 = nothing published).
pub const fw_lookup_req: u8 = 15;
pub const fw_lookup_ack: u8 = 16;
// v6: bulk transport. A shared-memory cap attached to a badged call
// does not cross; instead it becomes the SESSION'S BUFFER: the fabric
// maps it, tells the peer how many pages (call_req gained [buf_pages
// u16]), and the peer creates a twin and attaches THAT to the exported
// channel. From then on every call ships what changed in the caller's
// buffer since the last exchange (fw_bulk, before the call_req) and
// every reply ships what the service changed in the twin (fw_bulk_resp,
// before the call_resp) — protocols that move bytes through an attached
// buffer (the filesystem view, a script's input and value) cross the
// wire unmodified.
pub const fw_bulk: u8 = 17; // [export u32][off u32][len u16][bytes]
pub const fw_bulk_resp: u8 = 18; // [seq u32][off u32][len u16][bytes]
/// The holder of a remote channel is gone: the export behind it (unless
/// published) is dropped — a remotely spawned child sees peer_dead.
pub const fw_release: u8 = 19; // [export u32]
pub const fw_connect_req: u8 = 20; // [service u16][req u32] -> start a service unit via the peer's init
pub const fw_connect_ack: u8 = 21; // [req u32][session u32][code u8]
// A cross-node signal: set `bits` on the notification a peer published
// under NAME (two words). One-way, no reply — the peer's fabsvc finds the
// signal export by name and rings the local notification; a name it does
// not host is dropped. `bits` is 48-bit (it rides the control call packed
// with the node id).
pub const fw_notify: u8 = 22; // [name a u64][name b u64][bits u64]
/// A session buffer is at most this many pages (32 KB: a view's buffer).
pub const fab_bulk_pages: u64 = 8;
/// One bulk frame carries at most this many bytes: a whole 32 KB
/// buffer's worth, so a diff that big is one frame (the seal's tag and
/// the headers fit beside it in one tcp_send).
pub const fab_bulk_chunk: usize = 32000;
/// Services a node may publish to the pool (slots in fabsvc's table).

// QEMU slirp constants (static config; DHCP/SLAAC are not Phase 10
// problems). v4 net 10.0.2.0/24, v6 prefix fec0::/64.
pub const net_own_ip4: u32 = 0x0A00_020F; // 10.0.2.15
pub const net_gw_ip4: u32 = 0x0A00_0202; // 10.0.2.2
pub const net_echo_ip4: u32 = 0x0A00_0264; // 10.0.2.100 (guestfwd echo)
pub const net_echo_port: u64 = 9000;
pub const net_own_ip6: [2]u64 = .{ 0xfec0_0000_0000_0000, 0x15 }; // fec0::15
pub const net_gw_ip6: [2]u64 = .{ 0xfec0_0000_0000_0000, 0x2 }; // fec0::2

/// Parse an address as the protocol carries it: dotted IPv4 (v4-mapped
/// on the way in) or IPv6 with one `::`. null for anything else.
/// An address as text: dotted for a v4-mapped one, else IPv6 with the
/// longest run of zero groups as `::` (RFC 5952). `out` needs 40 bytes.
pub fn formatAddr(out: []u8, words: [2]u64) []const u8 {
    if (words[0] == 0 and (words[1] >> 32) == 0x0000_ffff) {
        const ip: u32 = @truncate(words[1]);
        return std.fmt.bufPrint(out, "{d}.{d}.{d}.{d}", .{ ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255 }) catch out[0..0];
    }
    var groups: [8]u16 = undefined;
    for (0..8) |i| {
        const w = if (i < 4) words[0] else words[1];
        groups[i] = @truncate(w >> @intCast((3 - (i % 4)) * 16));
    }
    // The longest run of zeros (two or more) becomes `::`.
    var best_at: usize = 8;
    var best_len: usize = 1;
    var i: usize = 0;
    while (i < 8) {
        if (groups[i] != 0) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < 8 and groups[j] == 0) j += 1;
        if (j - i > best_len) {
            best_at = i;
            best_len = j - i;
        }
        i = j;
    }
    var n: usize = 0;
    i = 0;
    while (i < 8) {
        if (i == best_at) {
            out[n] = ':';
            out[n + 1] = ':';
            n += 2;
            i += best_len;
            continue;
        }
        if (n > 0 and out[n - 1] != ':') {
            out[n] = ':';
            n += 1;
        }
        const t = std.fmt.bufPrint(out[n..], "{x}", .{groups[i]}) catch return out[0..n];
        n += t.len;
        i += 1;
    }
    return out[0..n];
}

pub fn parseAddr(text: []const u8) ?[2]u64 {
    if (std.mem.indexOfScalar(u8, text, ':') == null) {
        var v: u32 = 0;
        var octets: usize = 0;
        var cur: u32 = 0;
        var have = false;
        for (text) |c| {
            if (c == '.') {
                if (!have) return null;
                v = (v << 8) | cur;
                octets += 1;
                cur = 0;
                have = false;
            } else if (c >= '0' and c <= '9') {
                cur = cur * 10 + (c - '0');
                if (cur > 255) return null;
                have = true;
            } else return null;
        }
        if (!have or octets != 3) return null;
        return v4Words((v << 8) | cur);
    }
    // IPv6: up to eight 16-bit groups, one `::` standing for the zeros.
    var groups: [8]u16 = @splat(0);
    var head: usize = 0; // groups before ::
    var tail: [8]u16 = @splat(0);
    var ntail: usize = 0;
    var seen_gap = false;
    var i: usize = 0;
    while (i < text.len) {
        if (i + 1 < text.len and text[i] == ':' and text[i + 1] == ':') {
            if (seen_gap) return null;
            seen_gap = true;
            i += 2;
            continue;
        }
        if (text[i] == ':') {
            i += 1;
            continue;
        }
        var j = i;
        var g: u32 = 0;
        while (j < text.len and text[j] != ':') : (j += 1) {
            const d = std.fmt.charToDigit(text[j], 16) catch return null;
            g = (g << 4) | d;
            if (g > 0xffff) return null;
        }
        if (j == i) return null;
        if (seen_gap) {
            if (ntail == 8) return null;
            tail[ntail] = @intCast(g);
            ntail += 1;
        } else {
            if (head == 8) return null;
            groups[head] = @intCast(g);
            head += 1;
        }
        i = j;
    }
    if (!seen_gap and head != 8) return null;
    if (head + ntail > 8) return null;
    for (0..ntail) |k| groups[8 - ntail + k] = tail[k];
    var hi: u64 = 0;
    var lo: u64 = 0;
    for (0..4) |k| hi = (hi << 16) | groups[k];
    for (4..8) |k| lo = (lo << 16) | groups[k];
    return .{ hi, lo };
}

test "parseAddr reads dotted v4 (mapped) and v6 with a gap" {
    try std.testing.expectEqual(v4Words(net_echo_ip4), parseAddr("10.0.2.100").?);
    try std.testing.expectEqual(net_gw_ip6, parseAddr("fec0::2").?);
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("10.0.2.100", formatAddr(&buf, v4Words(net_echo_ip4)));
    try std.testing.expectEqualStrings("fec0::2", formatAddr(&buf, net_gw_ip6));
    try std.testing.expectEqualStrings("::1", formatAddr(&buf, .{ 0, 1 }));
    try std.testing.expectEqualStrings("::", formatAddr(&buf, .{ 0, 0 }));
    try std.testing.expectEqualStrings("fdcc::3", formatAddr(&buf, .{ 0xfdcc_0000_0000_0000, 3 }));
    try std.testing.expectEqualStrings("2001:db8:0:1:1::1", formatAddr(&buf, parseAddr("2001:db8:0:1:1::1").?)); // the longest run wins
    try std.testing.expectEqualStrings("2001:db8::1:0:0:1", formatAddr(&buf, parseAddr("2001:db8:0:0:1::1").?));
    for ([_][]const u8{ "1:2:3:4:5:6:7:8", "1::8", "1:0:0:2::" }) |t| {
        const round = formatAddr(&buf, parseAddr(t).?);
        try std.testing.expectEqualStrings(t, round);
    }
    try std.testing.expectEqual([2]u64{ 0, 1 }, parseAddr("::1").?);
    try std.testing.expectEqual([2]u64{ 0xfdcc_0000_0000_0000, 3 }, parseAddr("fdcc::3").?);
    try std.testing.expectEqual([2]u64{ 0x2001_0db8_0000_0000, 0x0000_0000_0000_0001 }, parseAddr("2001:db8:0:0:0:0:0:1").?);
    try std.testing.expect(parseAddr("10.0.2") == null);
    try std.testing.expect(parseAddr("10.0.2.300") == null);
    try std.testing.expect(parseAddr("fec0::2::3") == null);
    try std.testing.expect(parseAddr("host") == null);
    try std.testing.expect(parseAddr("1:2:3:4:5:6:7") == null);
}

// ---------------------------------------------------------------- rings
//
// The async transport: a submission ring and a completion ring in one
// shared page, single-producer/single-consumer each, with notification
// doorbells for wakeups. Entries carry the same typed message words as
// channels plus a correlation id — same semantics, different transport.
// The data plane needs no syscalls; only the doorbells do.

pub const ring_entries = 16;

pub const RingEntry = extern struct {
    id: u64,
    words: [4]u64,
};

pub const RingBuf = extern struct {
    sq_head: u32,
    sq_tail: u32,
    _pad0: [56]u8,
    cq_head: u32,
    cq_tail: u32,
    _pad1: [56]u8,
    sq: [ring_entries]RingEntry,
    cq: [ring_entries]RingEntry,

    pub fn init(self: *RingBuf) void {
        self.sq_head = 0;
        self.sq_tail = 0;
        self.cq_head = 0;
        self.cq_tail = 0;
    }

    pub fn sqPush(self: *RingBuf, e: RingEntry) bool {
        return push(&self.sq, &self.sq_head, &self.sq_tail, e);
    }

    pub fn sqPop(self: *RingBuf, out: *RingEntry) bool {
        return pop(&self.sq, &self.sq_head, &self.sq_tail, out);
    }

    pub fn cqPush(self: *RingBuf, e: RingEntry) bool {
        return push(&self.cq, &self.cq_head, &self.cq_tail, e);
    }

    pub fn cqPop(self: *RingBuf, out: *RingEntry) bool {
        return pop(&self.cq, &self.cq_head, &self.cq_tail, out);
    }

    fn push(ring: *[ring_entries]RingEntry, head: *u32, tail: *u32, e: RingEntry) bool {
        const t = @atomicLoad(u32, tail, .monotonic);
        const h = @atomicLoad(u32, head, .acquire);
        if (t -% h == ring_entries) return false; // full
        ring[t % ring_entries] = e;
        @atomicStore(u32, tail, t +% 1, .release);
        return true;
    }

    fn pop(ring: *[ring_entries]RingEntry, head: *u32, tail: *u32, out: *RingEntry) bool {
        const h = @atomicLoad(u32, head, .monotonic);
        const t = @atomicLoad(u32, tail, .acquire);
        if (h == t) return false; // empty
        out.* = ring[h % ring_entries];
        @atomicStore(u32, head, h +% 1, .release);
        return true;
    }
};

comptime {
    std.debug.assert(@sizeOf(RingBuf) <= 4096);
}

pub const LogReply = union(enum(u64)) {
    ok: void,
};

/// Pack a short string into three message words (nul-padded, max 24 bytes).
pub fn strToWords(s: []const u8) [3]u64 {
    var bytes: [24]u8 = @splat(0);
    const n = @min(s.len, 24);
    @memcpy(bytes[0..n], s[0..n]);
    return .{
        std.mem.readInt(u64, bytes[0..8], .little),
        std.mem.readInt(u64, bytes[8..16], .little),
        std.mem.readInt(u64, bytes[16..24], .little),
    };
}

/// Unpack; returns the slice up to the first nul within `buf`.
pub fn wordsToStr(buf: *[24]u8, w: [3]u64) []const u8 {
    std.mem.writeInt(u64, buf[0..8], w[0], .little);
    std.mem.writeInt(u64, buf[8..16], w[1], .little);
    std.mem.writeInt(u64, buf[16..24], w[2], .little);
    var n: usize = 0;
    while (n < 24 and buf[n] != 0) n += 1;
    return buf[0..n];
}

/// Header at the start of a flat user image ("MOSS" magic). Written by the
/// user program's entry assembly from linker-script symbols; read by the
/// kernel loader. All sizes are from the image base, 4K-aligned. The name
/// makes an image self-describing: it is the child's domain name and
/// must match the catalog entry it was staged from.
pub const UserImageHeader = extern struct {
    magic: u32,
    /// The user stack the image asks for, in pages; 0 takes the kernel's
    /// default (64 pages, 256 KB). The interpreter hosts (msh, mshrun)
    /// ask for 128: a TLS handshake called from inside a script function
    /// overflowed 256 KB (2026-09-18), and the stack is the image's to
    /// know, not every spawner's to guess. Was an unused `version` word.
    stack_pages: u32,
    text_size: u64,
    load_size: u64,
    /// Where the memory spawn commits ends: [load_size, commit_size) of
    /// the .bss is charged and promised at spawn; [commit_size, mem_size)
    /// is reserved, not committed, for the program to `mem_commit` as it
    /// grows (DESIGN, "Committed memory"). The linker puts it after the
    /// ordinary .bss and before what a program marks `usys.reserved`; a
    /// program that marks nothing has commit_size = mem_size, its whole
    /// .bss committed at spawn.
    commit_size: u64,
    mem_size: u64,
    name: [16]u8, // NUL-padded

    pub const expected_magic: u32 = 0x53534f4d; // "MOSS" little-endian

    pub fn nameSlice(h: *const UserImageHeader) []const u8 {
        var n: usize = 0;
        while (n < h.name.len and h.name[n] != 0) n += 1;
        return h.name[0..n];
    }
};

comptime {
    std.debug.assert(@sizeOf(UserImageHeader) == 56);
}

/// Where the catalog entry lives in the boot archive.
pub fn imagePath(id: ImageId) []const u8 {
    switch (id) {
        inline else => |t| return "img/" ++ @tagName(t),
    }
}

/// Look a path up in a MARC archive. Pure and allocation-free: usable by
/// the kernel's boot drivers, init, fssvc, and any spawner alike.
pub fn marcFind(blob: []const u8, path: []const u8) ?[]const u8 {
    if (blob.len < 4 or !std.mem.eql(u8, blob[0..4], marc_magic)) return null;
    var off: usize = 4;
    while (off + 8 <= blob.len) {
        const plen = std.mem.readInt(u32, blob[off..][0..4], .little);
        const dlen = std.mem.readInt(u32, blob[off + 4 ..][0..4], .little);
        off += 8;
        if (off + plen + dlen > blob.len) return null;
        const p = blob[off .. off + plen];
        const data = blob[off + plen .. off + plen + dlen];
        off += plen + dlen;
        if (std.mem.eql(u8, p, path)) return data;
    }
    return null;
}

/// Walk every entry of a MARC archive.
pub const MarcIter = struct {
    blob: []const u8,
    off: usize,

    pub const Entry = struct { path: []const u8, data: []const u8 };

    pub fn next(it: *MarcIter) ?Entry {
        if (it.off + 8 > it.blob.len) return null;
        const plen = std.mem.readInt(u32, it.blob[it.off..][0..4], .little);
        const dlen = std.mem.readInt(u32, it.blob[it.off + 4 ..][0..4], .little);
        const start = it.off + 8;
        if (start + plen + dlen > it.blob.len) return null;
        it.off = start + plen + dlen;
        return .{ .path = it.blob[start .. start + plen], .data = it.blob[start + plen .. start + plen + dlen] };
    }
};

pub fn marcIter(blob: []const u8) MarcIter {
    if (blob.len < 4 or !std.mem.eql(u8, blob[0..4], marc_magic)) return .{ .blob = blob, .off = blob.len };
    return .{ .blob = blob, .off = 4 };
}

/// Which units start eagerly at boot: a unit lists the profiles it is
/// eager under (`profiles: [system, blk]`). The kernel reads `profile=`
/// from the boot arguments and passes it to root, root to init, so one
/// archive serves the interactive system and every unit-file drill.
/// `login` boots the multi-user system: a login prompt on every
/// console; `session` is what a session's init starts (its units live in
/// the user's home, else the archive's conf/session/ template).
pub const BootProfile = enum(u64) { system = 0, blk = 1, fs = 2, net = 3, guest = 4, users = 5, login = 6, session = 7, flogin = 8, fjoin = 9, dot = 10, gpu = 11, term = 12, input = 13, seat = 14, gseat = 15, comp = 16, focus = 17, trust = 18, readers = 19, gui = 20, guilogin = 21, gtrust = 22, gsession = 23, lconsole = 24, gisession = 25, gboom = 26, fontrescan = 27, ptr = 28, pointer = 29, guiclick = 30, fontscale = 31, guishell = 32, fabgui = 33, fabsig = 34, fabsigtx = 35, locale = 36, localeupd = 37, desktop = 38, topbar = 39, dock = 40, listdemo = 41, explorer = 42, browse = 43, browsehost = 44, netbrowse = 45, cascade = 46, terminal = 47, editor = 48, activity = 49, netconf = 50, console = 51, nodes = 52, nodevm = 53, web = 54, webpage = 55, browser = 56, jsrun = 57, acid3 = 58, webfab = 59, webnode = 60, webexithost = 61, serial = 62, install = 63, update = 64, updkey = 65, usb = 66, usbhid = 67, firstboot = 68, passform = 69, help = 70, updgui = 71, keptring = 72, notices = 73, noticeprefs = 74, noticehub = 75, noticefab = 76, noticefabtx = 77, noticetime = 78, flipfake = 79, trial = 80, flipbare = 81, flipstand = 82, flipstandfail = 83, fliplate = 84, fliplatelost = 85, keys = 86, alttab = 87, dnsfilter = 88, sitecheck = 89, bench = 90 };
/// A session's unit template in the boot archive.
pub const session_unit_dir = "conf/session/";
/// The graphical session template: what a GUI session (a mode-3 init with
/// a display cap) runs when the user's home has no `conf/units/` of its own.
pub const session_gui_unit_dir = "conf/sessiongui/";
/// The home skeleton: files a session's init copies into a fresh home's
/// `conf/` on first login (if absent), so a new user starts with config of
/// their own — currently the per-user font layer (`conf/skel/font.msh`).
pub const home_skel_dir = "conf/skel/";

/// Unit files: `conf/units/<name>.msh` in the boot archive (served at
/// boot/conf/units/ by fssvc) — mshl data literals init reads to spawn
/// and wire every program (see boot/conf/units/ and DESIGN).
pub const unit_dir = "conf/units/";
pub const unit_ext = ".msh";
/// The archive's library: modules a script reaches with `use NAME`,
/// installed into the store as content-addressed sources.
pub const lib_dir = "lib/";
/// Archive entries under this prefix are seeded into the `assets/` tier
/// of the filesystem at first boot: reference data (trust roots, and in
/// time timezone and locale databases) a running system reads and
/// updates in place, not baked into the read-only archive.
pub const assets_dir = "assets/";

test {
    _ = keptring;
    _ = sdident;
    _ = busgate;
    _ = menus;
    _ = apps;
    _ = civil;
    _ = tz;
    _ = sizes;
}

test "marcFind walks an archive and misses cleanly" {
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    @memcpy(buf[0..4], marc_magic);
    n = 4;
    for ([_]struct { p: []const u8, d: []const u8 }{
        .{ .p = "etc/motd", .d = "hi\n" },
        .{ .p = "img/hello", .d = "MOSS" },
    }) |e| {
        std.mem.writeInt(u32, buf[n..][0..4], @intCast(e.p.len), .little);
        std.mem.writeInt(u32, buf[n + 4 ..][0..4], @intCast(e.d.len), .little);
        n += 8;
        @memcpy(buf[n .. n + e.p.len], e.p);
        n += e.p.len;
        @memcpy(buf[n .. n + e.d.len], e.d);
        n += e.d.len;
    }
    try std.testing.expectEqualStrings("MOSS", marcFind(buf[0..n], imagePath(.hello)).?);
    try std.testing.expectEqualStrings("hi\n", marcFind(buf[0..n], "etc/motd").?);
    try std.testing.expect(marcFind(buf[0..n], "img/nope") == null);
    try std.testing.expect(marcFind("junk", "etc/motd") == null);
}

/// Entry convention for user programs: x0 holds the debug-log capability
/// handle (as bits), or 0 when the manifest granted none.
pub const user_image_base: u64 = 0x40_0000;

test "typed messages round-trip through the four data words" {
    const req: CalcRequest = .{ .add = .{ .a = 17, .b = 25 } };
    const words = encodeMsg(CalcRequest, req);
    const back = decodeMsg(CalcRequest, words) orelse return error.DecodeFailed;
    try std.testing.expectEqual(req, back);

    const greet = encodeMsg(CalcRequest, .greet);
    try std.testing.expectEqual(CalcRequest.greet, decodeMsg(CalcRequest, greet).?);

    // A junk tag decodes to null, never to a wrong message.
    try std.testing.expectEqual(@as(?CalcRequest, null), decodeMsg(CalcRequest, .{ 99, 0, 0, 0 }));
}

test "strings round-trip through message words" {
    const w = strToWords("worker msg 7");
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("worker msg 7", wordsToStr(&buf, w));
    const empty = strToWords("");
    try std.testing.expectEqualStrings("", wordsToStr(&buf, empty));
}

test "rings push and pop with wraparound, full and empty detected" {
    var page: [4096]u8 align(64) = @splat(0);
    const rb: *RingBuf = @ptrCast(@alignCast(&page));
    rb.init();

    var out: RingEntry = undefined;
    try std.testing.expect(!rb.sqPop(&out)); // empty

    // Fill completely, then overflow must be refused.
    for (0..ring_entries) |i| {
        try std.testing.expect(rb.sqPush(.{ .id = i, .words = .{ i, 0, 0, 0 } }));
    }
    try std.testing.expect(!rb.sqPush(.{ .id = 99, .words = @splat(0) }));

    // Drain in order.
    for (0..ring_entries) |i| {
        try std.testing.expect(rb.sqPop(&out));
        try std.testing.expectEqual(@as(u64, i), out.id);
    }
    try std.testing.expect(!rb.sqPop(&out));

    // Wraparound: interleave 3 full cycles.
    for (0..3 * ring_entries) |i| {
        try std.testing.expect(rb.cqPush(.{ .id = i, .words = @splat(i) }));
        try std.testing.expect(rb.cqPop(&out));
        try std.testing.expectEqual(@as(u64, i), out.id);
    }
}

test "handle round-trips through its integer representation" {
    const h: Handle = .{ .slot = 7, .generation = 42 };
    const bits: u64 = @bitCast(h);
    const back: Handle = @bitCast(bits);
    try std.testing.expect(h.eql(back));
    try std.testing.expect(!h.eql(Handle.invalid));
}

test "wheel deltas retain sign and are never coalesced into pointer motion" {
    const up = ptrArg(10, 20, 0x0101);
    const down = ptrArg(10, 20, 0xff00);
    try std.testing.expectEqual(@as(i8, 1), ptrWheel(ptrBtn(up)));
    try std.testing.expectEqual(@as(i8, -1), ptrWheel(ptrBtn(down)));
    try std.testing.expectEqual(@as(u64, 10), ptrX(down));
    try std.testing.expectEqual(@as(u64, 20), ptrY(down));
    try std.testing.expect(!pointerCanCoalesce(0, 0xff00, 0xff00));
    try std.testing.expect(!pointerCanCoalesce(0, 0, 0x0100));
}

// ------------------------------------------------------- known-bad sites
//
// The list service (`sitecheck`, user/sitecheck.zig): one domain that
// keeps the machine's downloaded lists of known-bad sites and answers
// "is this host or URL on one" over a channel. A client `register`s for
// an end badged for it alone and attaches a buffer; the question and
// the records cross in that buffer. The asking end (`sitecheck`) checks
// and reads status; the control end (`sitecheck_control`, and any end
// registered from it) also enables, adds, removes and updates lists.
// "Unavailable" is not "clean": a client is told when there is nothing
// to ask, and can say that protection is off rather than that a site
// is fine.

pub const SiteReq = union(enum(u64)) {
    /// -> registered + an end badged for this client (a control end
    /// when asked on one).
    register: void,
    /// + shm cap: this client's buffer (a page at least).
    attach_buf: void,
    /// Is the host or URL at buf[0..len] listed? -> `listed` (the
    /// list's name NUL-padded at buf[0..32]), `clean`, `unavailable`,
    /// or `site_err.bad` (no host can be had from it: a Unicode name is
    /// asked in its punycode form).
    check: struct { len: u64 },
    /// List `index`'s SiteListStatus into the buffer -> status{n: how
    /// many lists there are}; `site_err.not_found` past the end.
    status: struct { index: u64 },
    /// Control: list `index` on (1) or off (0), kept across restarts.
    /// Turning one on fetches it soon. -> ok
    enable: struct { index: u64, on: u64 },
    /// Control: an administrator's own list, a SiteListDef in the
    /// buffer -> ok, or `exists`, `bad`, `not_https`, `full`.
    add: void,
    /// Control: remove an administrator's list (`not_custom` for one of
    /// the shipped table's: those are turned off, not removed).
    remove: struct { index: u64 },
    /// Control: fetch list `index` now (`site_all`: every enabled one),
    /// whatever its schedule says. -> ok once asked; the outcome is in
    /// its status.
    update: struct { index: u64 },
};

pub const site_all: u64 = std.math.maxInt(u64);

pub const SiteResp = union(enum(u64)) {
    ok: void,
    registered: void,
    /// On none of the loaded lists. `loaded` of `enabled` lists were
    /// asked (fewer when some have not arrived yet).
    clean: struct { loaded: u64, enabled: u64 },
    /// On list `list` (its index), of category `category`
    /// (SiteCategory), fetched `age_s` seconds ago.
    listed: struct { list: u64, category: u64, age_s: u64 },
    /// Nothing to ask: SiteUnavailable says why.
    unavailable: struct { why: u64 },
    status: struct { n: u64 },
    site_err: struct { code: u64 },
};

pub const SiteUnavailable = enum(u64) {
    /// No list is enabled: protection is off.
    no_lists_enabled = 1,
    /// Lists are enabled and none has arrived yet (or every one failed
    /// to load).
    not_loaded_yet = 2,
};

pub const SiteErr = enum(u64) { bad = 1, denied = 2, no_buffer = 3, not_found = 4, full = 5, exists = 6, not_https = 7, not_custom = 8 };

/// The words a list's category and format are said in (lib/sitelist.zig
/// keeps the same order).
pub const SiteCategory = enum(u8) { malware = 0, phishing = 1, scam = 2, threat = 3, other = 4 };
pub const SiteFormat = enum(u8) { hosts = 0, domains = 1, adblock = 2, urls = 3 };

/// Where a list stands.
pub const SiteListState = enum(u8) {
    /// Enabled, and no generation of it is loaded (never fetched yet,
    /// or its file did not verify).
    none = 0,
    /// Answering from a compiled list.
    loaded = 1,
    /// Off: not asked, not fetched.
    off = 2,
};

/// A list as `status` writes it.
pub const SiteListStatus = struct {
    name: [32]u8 = @splat(0),
    url: [256]u8 = @splat(0),
    licence: [160]u8 = @splat(0),
    /// The last fetch's failure, or empty.
    last_error: [64]u8 = @splat(0),
    format: SiteFormat = .domains,
    category: SiteCategory = .other,
    state: SiteListState = .off,
    enabled: bool = false,
    custom: bool = false,
    /// A fetch is running now.
    fetching: bool = false,
    failures: u32 = 0,
    /// Fetches finished since the service started, whatever came of
    /// each (a new generation swapped in, not modified, failed): what a
    /// caller that asked for an update waits to see move.
    fetches: u32 = 0,
    /// Distinct entries answering now, lines read and lines skipped (in
    /// the generation loaded).
    entries: u64 = 0,
    lines: u64 = 0,
    skipped: u64 = 0,
    /// Unix seconds: when the loaded generation was fetched, when the
    /// source was last asked (a 304 counts), when it will be next (0:
    /// not scheduled).
    fetched_s: i64 = 0,
    checked_s: i64 = 0,
    next_s: i64 = 0,

    pub const size = 576;
    pub fn text(field: []const u8) []const u8 {
        return std.mem.sliceTo(field, 0);
    }
    pub fn encode(r: *const SiteListStatus, out: *[size]u8) void {
        @memset(out, 0);
        @memcpy(out[0..32], &r.name);
        @memcpy(out[32..288], &r.url);
        @memcpy(out[288..448], &r.licence);
        @memcpy(out[448..512], &r.last_error);
        out[512] = @intFromEnum(r.format);
        out[513] = @intFromEnum(r.category);
        out[514] = @intFromEnum(r.state);
        out[515] = @intFromBool(r.enabled);
        out[516] = @intFromBool(r.custom);
        out[517] = @intFromBool(r.fetching);
        std.mem.writeInt(u32, out[520..524], r.failures, .little);
        std.mem.writeInt(u32, out[524..528], r.fetches, .little);
        std.mem.writeInt(u64, out[528..536], r.entries, .little);
        std.mem.writeInt(u64, out[536..544], r.lines, .little);
        std.mem.writeInt(u64, out[544..552], r.skipped, .little);
        std.mem.writeInt(i64, out[552..560], r.fetched_s, .little);
        std.mem.writeInt(i64, out[560..568], r.checked_s, .little);
        std.mem.writeInt(i64, out[568..576], r.next_s, .little);
    }
    pub fn decode(b: *const [size]u8) ?SiteListStatus {
        var r: SiteListStatus = .{};
        r.name = b[0..32].*;
        r.url = b[32..288].*;
        r.licence = b[288..448].*;
        r.last_error = b[448..512].*;
        r.format = std.enums.fromInt(SiteFormat, b[512]) orelse return null;
        r.category = std.enums.fromInt(SiteCategory, b[513]) orelse return null;
        r.state = std.enums.fromInt(SiteListState, b[514]) orelse return null;
        r.enabled = b[515] != 0;
        r.custom = b[516] != 0;
        r.fetching = b[517] != 0;
        r.failures = std.mem.readInt(u32, b[520..524], .little);
        r.fetches = std.mem.readInt(u32, b[524..528], .little);
        r.entries = std.mem.readInt(u64, b[528..536], .little);
        r.lines = std.mem.readInt(u64, b[536..544], .little);
        r.skipped = std.mem.readInt(u64, b[544..552], .little);
        r.fetched_s = std.mem.readInt(i64, b[552..560], .little);
        r.checked_s = std.mem.readInt(i64, b[560..568], .little);
        r.next_s = std.mem.readInt(i64, b[568..576], .little);
        return r;
    }
};

/// An administrator's list, as `add` takes it.
pub const SiteListDef = struct {
    name: [32]u8 = @splat(0),
    url: [256]u8 = @splat(0),
    licence: [160]u8 = @splat(0),
    format: SiteFormat = .domains,
    category: SiteCategory = .other,

    pub const size = 456;
    pub fn encode(r: *const SiteListDef, out: *[size]u8) void {
        @memset(out, 0);
        @memcpy(out[0..32], &r.name);
        @memcpy(out[32..288], &r.url);
        @memcpy(out[288..448], &r.licence);
        out[448] = @intFromEnum(r.format);
        out[449] = @intFromEnum(r.category);
    }
    pub fn decode(b: *const [size]u8) ?SiteListDef {
        var r: SiteListDef = .{};
        r.name = b[0..32].*;
        r.url = b[32..288].*;
        r.licence = b[288..448].*;
        r.format = std.enums.fromInt(SiteFormat, b[448]) orelse return null;
        r.category = std.enums.fromInt(SiteCategory, b[449]) orelse return null;
        return r;
    }
};

test "site list records round-trip" {
    var st: SiteListStatus = .{ .format = .urls, .category = .phishing, .state = .loaded, .enabled = true, .entries = 2_000_000, .lines = 2_000_001, .skipped = 1, .fetched_s = 1_797_000_000, .checked_s = 1_797_000_100, .next_s = 1_797_086_400, .failures = 3, .fetches = 9 };
    @memcpy(st.name[0..7], "urlhaus");
    @memcpy(st.last_error[0..7], "timeout");
    var b: [SiteListStatus.size]u8 = undefined;
    st.encode(&b);
    const d = SiteListStatus.decode(&b).?;
    try std.testing.expectEqual(st, d);
    try std.testing.expectEqualStrings("urlhaus", SiteListStatus.text(&d.name));
    var def: SiteListDef = .{ .format = .hosts, .category = .malware };
    @memcpy(def.name[0..2], "my");
    var db: [SiteListDef.size]u8 = undefined;
    def.encode(&db);
    try std.testing.expectEqual(def, SiteListDef.decode(&db).?);
}
