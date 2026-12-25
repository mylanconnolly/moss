const std = @import("std");
const builtin = @import("builtin");
const check_filter = @import("tools/check_filter.zig");
const script_lib = @import("lib/script.zig");
const families_lib = @import("lib/web/families.zig");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const host_target = b.standardTargetOptions(.{});
    // User programs default to ReleaseSafe: the FS/crypto hot paths live
    // in userspace and Debug costs them ~2-5x, while ReleaseSafe keeps
    // every bounds/overflow check. The kernel follows -Doptimize (Debug
    // by default) — it has no hot loops that matter yet.
    // check: `-Dsoak=N` runs every OS test N times (intermittent failures
    // surface under repetition); `-Donly=a,b` runs only those tests (the
    // `+rs` rows are the ReleaseSafe kernel pass, e.g. `ipc+rs`);
    // `-Djobs=N` runs N drills at once (default half the idle cores, 3 to
    // 8; `-Djobs=1` is the sequential flake-hunt mode).
    const soak = b.option(u32, "soak", "check: run each OS test this many times") orelse 1;
    const copies = b.option(u16, "copies", "check: the whole run this many times at once, each in zig-out/soak/N (with -Donly and -Dsoak: a flaky hunt, in parallel)") orelse 1;
    const lane = b.option(u16, "lane", "check: run in zig-out/soak/laneN with ports of its own, beside another check started separately (the other architecture's)") orelse 0;
    const jobs = b.option(u16, "jobs", "check: run this many OS tests at once (default half the idle cores, 3 to 8; 1 = sequential)") orelse 0;
    const only = b.option([]const u8, "only", "check: run only these OS tests (comma-separated; `name+rs` = ReleaseSafe pass)");
    const host_tests = b.option(bool, "host-tests", "check: run the host unit tests first (default: yes for the whole gate, no with -Donly)") orelse (only == null);
    const force_tcg = b.option(bool, "tcg", "check (x86_64): software emulation even where KVM exists — QEMU's full `max` CPU (PCIDs) instead of the host's") orelse false;
    const require_kvm = b.option(bool, "require-kvm", "check (x86_64): require KVM; fail instead of falling back to TCG") orelse false;
    // Host tools only (js, jsbench, webshot): keep frame pointers so the
    // native profiler (tools/nativeprof.zig) can walk the callers.
    const host_fp: ?bool = if (b.option(bool, "frame-pointers", "host tools (js, jsbench, webshot): keep frame pointers, for the native profiler's stacks (JS_NATIVE_PROFILE, WEBSHOT_NATIVE_PROFILE)") orelse false) false else null;
    const force_hvf = b.option(bool, "hvf", "check (aarch64): Hypervisor.framework instead of TCG (-cpu host, no EL2: skip the hypervisor drills with -Donly)") orelse false;
    const user_optimize = b.option(
        std.builtin.OptimizeMode,
        "user-optimize",
        "Optimize mode for user programs (default ReleaseSafe)",
    ) orelse .ReleaseSafe;
    const panic_test = b.option(
        bool,
        "panic-test",
        "Panic after boot to exercise the panic handler",
    ) orelse false;
    const fault_test = b.option(
        bool,
        "fault-test",
        "Read unmapped memory after boot to exercise fault reporting",
    ) orelse false;
    const sched_test = b.option(
        bool,
        "sched-test",
        "Run pinned + migrating threads across all cores after boot",
    ) orelse false;
    const domain_test = b.option(
        bool,
        "domain-test",
        "Spawn, revoke, and leak-check user domains after boot",
    ) orelse false;
    const ipc_test = b.option(
        bool,
        "ipc-test",
        "Run the IPC demo: typed RPC, cap grants, fault-as-message, peer death",
    ) orelse false;
    const init_test = b.option(
        bool,
        "init-test",
        "Boot the userspace root/init tree: lazy activation, supervised restarts, re-wiring",
    ) orelse false;
    const sandbox_test = b.option(
        bool,
        "sandbox-test",
        "Run the sandbox demo: interposition proxy, nested domains, subtree revocation, benchmarks",
    ) orelse false;
    const flap_test = b.option(
        bool,
        "flap-test",
        "Run the supervision-restart drill: budget exhaustion escalates up the tree",
    ) orelse false;
    const guest_test = b.option(
        bool,
        "guest-test",
        "Run the guest drill: a userspace VMM boots a moss kernel as an EL1 guest",
    ) orelse false;
    const cpu_test = b.option(
        bool,
        "cpu-test",
        "Run the CPU drill: budgets throttle a domain to its share, a partition keeps a core to one domain",
    ) orelse false;
    const pan_test = b.option(
        bool,
        "pan-test",
        "Run the PAN drill: a syscall touches user memory outside a uaccess window and must fault",
    ) orelse false;
    const vmnode_test = b.option(
        bool,
        "vmnode-test",
        "Run the pool-node drill: a moss guest with passed-through devices joins the fabric as node 2",
    ) orelse false;
    const vm_test = b.option(
        bool,
        "vm-test",
        "Run the VM drill: a userspace VMM runs a bare-metal EL1 guest in a stage-2 world",
    ) orelse false;
    const smmu_test = b.option(
        bool,
        "smmu-test",
        "Run the IOMMU drill: the block drill through the SMMU, then a rogue DMA refused",
    ) orelse false;
    const blk_test = b.option(
        bool,
        "blk-test",
        "Run the virtio-blk demo (use with zig build run-blk, which attaches a disk)",
    ) orelse false;
    const sysvol_test = b.option(
        bool,
        "sysvol-test",
        "Run the filesystem drill on a GPT partition behind the system volume's key service (twice on one disk)",
    ) orelse false;
    const fs_test = b.option(
        bool,
        "fs-test",
        "Run the filesystem demo: per-process namespace views on real storage (use run-blk)",
    ) orelse false;
    const gpu_test = b.option(
        bool,
        "gpu-test",
        "Run the virtio-gpu drill: bring up a scanout, screendumped over QMP by the runner",
    ) orelse false;
    const term_test = b.option(
        bool,
        "term-test",
        "Run the terminal drill: a glyph grid rendered on a surface, screendumped over QMP",
    ) orelse false;
    const input_test = b.option(
        bool,
        "input-test",
        "Run the virtio-input drill: key presses injected over QMP, decoded by the driver",
    ) orelse false;
    const seat_test = b.option(
        bool,
        "seat-test",
        "Run the graphical seat drill: a session on the terminal, keys injected over QMP",
    ) orelse false;
    const gseat_test = b.option(
        bool,
        "gseat-test",
        "Run the real-msh graphical seat: msh on the terminal, commands typed over QMP",
    ) orelse false;
    const comp_test = b.option(
        bool,
        "comp-test",
        "Run the compositor drill: overlapping windowed surfaces, screendumped over QMP",
    ) orelse false;
    const focus_test = b.option(
        bool,
        "focus-test",
        "Run the focus drill: the compositor routes keys to the focused window",
    ) orelse false;
    const trust_test = b.option(
        bool,
        "trust-test",
        "Run the trusted-path drill: a login greeter claims the trusted path; a hostile client is refused and cannot capture the keyboard",
    ) orelse false;
    const readers_test = b.option(
        bool,
        "readers-test",
        "Run the concurrent-input drill: a client parks a next_input while another keeps committing — the compositor serves both",
    ) orelse false;
    const ptr_test = b.option(
        bool,
        "ptr-test",
        "Run the pointer driver drill: a virtio-input tablet's moves + click injected over QMP, decoded by inputsvc",
    ) orelse false;
    const pointer_test = b.option(
        bool,
        "pointer-test",
        "Run the compositor pointer drill: the cursor + click routed to the surface under it",
    ) orelse false;
    const guiclick_test = b.option(
        bool,
        "guiclick-test",
        "Run the mshl GUI pointer drill: a click fires the widget under the cursor",
    ) orelse false;
    const fontscale_test = b.option(
        bool,
        "fontscale-test",
        "Run the per-user font-scale drill: a session pushes a user's font layer to fontsvc",
    ) orelse false;
    const guishell_test = b.option(
        bool,
        "guishell-test",
        "Run the post-login GUI shell drill: a graphical session runs as the user, ended by a log-out",
    ) orelse false;
    const guishellro_test = b.option(
        bool,
        "guishellro-test",
        "Run the non-admin settings drill: bob logs in, the system pane is read-only",
    ) orelse false;
    const display_test = b.option(
        bool,
        "display-test",
        "Run the display-settings drill: live resolution changes, expiry rollback, and the saved mode",
    ) orelse false;
    const largetext_test = b.option(
        bool,
        "largetext-test",
        "Run the large-text drill: Settings and the Editor's menus at 3x text on 1024x768",
    ) orelse false;
    const power_test = b.option(
        bool,
        "power-test",
        "Run the power drill: the system menu's Shut Down ends the machine through the session and system inits",
    ) orelse false;
    const restart_test = b.option(
        bool,
        "restart-test",
        "Run the restart drill: the system menu's Restart resets the machine the same way",
    ) orelse false;
    const keptring_test = b.option(
        bool,
        "keptring-test",
        "Run the kept-ring drill: panics with panic=reset, early and late, and the kept log recovers both",
    ) orelse false;
    const notices_test = b.option(
        bool,
        "notices-test",
        "Run the notices drill: three graphical sessions in a row (alice, alice again, bob) post, list, ask, are refused, and find their history",
    ) orelse false;
    const fabgui_test = b.option(
        bool,
        "fabgui-test",
        "Run the fabric GUI drill: a GUI whose app runs on another node over the fabric",
    ) orelse false;
    const fabsignal_test = b.option(
        bool,
        "fabsignal-test",
        "Run the cross-node signal drill: one node rings a notification another waits on",
    ) orelse false;
    const locale_test = b.option(
        bool,
        "locale-test",
        "Run the locale drill: CLDR number/date/money formatting from assets/locale",
    ) orelse false;
    const localeupd_test = b.option(
        bool,
        "localeupd-test",
        "Run the locale auto-updater drill: fetch a fresher cldr.db over TLS and install it",
    ) orelse false;
    const dnsfilter_test = b.option(
        bool,
        "dnsfilter-test",
        "Run the filtering-resolver drill: the machine's choice of resolvers, blocked names, no fallback",
    ) orelse false;
    const sitecheck_test = b.option(
        bool,
        "sitecheck-test",
        "Run the list service drill: known-bad sites fetched, compiled and asked",
    ) orelse false;
    const bench_test = b.option(
        bool,
        "bench-test",
        "Run the bench drill: the machine and pixels groups complete, and a shared buffer blends as its own memory does",
    ) orelse false;
    const desktop_test = b.option(
        bool,
        "desktop-test",
        "Run the desktop drill: two movable windows on one compositor (move/raise/close)",
    ) orelse false;
    const topbar_test = b.option(
        bool,
        "topbar-test",
        "Run the top-bar drill: a resident menu bar with a clock and a dropdown system menu",
    ) orelse false;
    const dock_test = b.option(
        bool,
        "dock-test",
        "Run the dock drill: a resident dock launches an app unit through init, which opens its window",
    ) orelse false;
    const listdemo_test = b.option(
        bool,
        "listdemo-test",
        "Run the list-widget drill: a scrollable, selectable columned list -- selection, scrolling, activation",
    ) orelse false;
    const explorer_test = b.option(
        bool,
        "explorer-test",
        "Run the file-explorer drill: a two-pane explorer browses the disk hierarchy",
    ) orelse false;
    const netconf_test = b.option(
        bool,
        "netconf-test",
        "Run the interface-configuration drill: two NICs, a static configuration over the control endpoint, echo on both segments",
    ) orelse false;
    const activity_test = b.option(
        bool,
        "activity-test",
        "Run the Activity drill: the task-manager app lists the session's units and force-quits one",
    ) orelse false;
    const updgui_test = b.option(
        bool,
        "updgui-test",
        "Run the Software Update drill: the window checks the update server, installs what it offers through the update service, and the runner reads the boot partition (profile=updgui)",
    ) orelse false;
    const help_test = b.option(
        bool,
        "help-test",
        "Run the Help drill: the documentation in a window, a page drawn by the web engine with no network, the list, a link and a search (profile=help)",
    ) orelse false;
    const console_test = b.option(
        bool,
        "console-test",
        "Run the Console drill: the log viewer reads the kernel's ring, filters, pauses and follows it",
    ) orelse false;
    const nodes_test = b.option(
        bool,
        "nodes-test",
        "Run the Nodes drill: two nodes, the app lists the fabric's membership and checks the peer",
    ) orelse false;
    const nodevm_test = b.option(
        bool,
        "nodevm-test",
        "Run the guest-node drill: the Nodes app starts a moss guest in a VM, which joins the fabric, answers, and is stopped",
    ) orelse false;
    const browse_test = b.option(
        bool,
        "browse-test",
        "Run the remote-browse drill: node 1 lists node 2's files over the fabric",
    ) orelse false;
    const netbrowse_test = b.option(
        bool,
        "netbrowse-test",
        "Run the networked-explorer drill: node 2's GUI explorer browses node 1's files over the fabric",
    ) orelse false;
    const webfab_test = b.option(
        bool,
        "webfab-test",
        "Run the two-node browser drill: node 1's Web app hosts a tab's page on node 2's webnode over the fabric",
    ) orelse false;
    const webexit_test = b.option(
        bool,
        "webexit-test",
        "Run the exit-node drill: node 1's Web app fetches a tab through node 2's webexit over the fabric",
    ) orelse false;
    const cascade_test = b.option(
        bool,
        "cascade-test",
        "Run the window-cascade drill: two centred windows must open at distinct origins",
    ) orelse false;
    const terminal_test = b.option(
        bool,
        "terminal-test",
        "Run the terminal drill: a windowed terminal runs a command and closes",
    ) orelse false;
    const editor_test = b.option(bool, "editor-test", "Run the native editor editing and persistence drill") orelse false;
    const gui_test = b.option(
        bool,
        "gui-test",
        "Run the mshl GUI drill: a GUI defined in mshl as pure view/update, rendered and keyboard-driven",
    ) orelse false;
    const guilogin_test = b.option(
        bool,
        "guilogin-test",
        "Run the mshl GUI login drill: a login form in mshl with text-input fields",
    ) orelse false;
    const gtrust_test = b.option(
        bool,
        "gtrust-test",
        "Run the mshl trusted-login drill: an mshl login form on the trusted path (secure strip)",
    ) orelse false;
    const gsession_test = b.option(
        bool,
        "gsession-test",
        "Run the GUI front-door drill: an mshl trusted login form authenticates against usersvc and opens a real session",
    ) orelse false;
    const lconsole_test = b.option(
        bool,
        "lconsole-test",
        "Run the login-with-console isolation drill: login opens an interactive msh on a graphical terminal",
    ) orelse false;
    const gisession_test = b.option(
        bool,
        "gisession-test",
        "Run the interactive GUI session drill: GUI login opens a real msh on a graphical terminal",
    ) orelse false;
    const gboom_test = b.option(
        bool,
        "gboom-test",
        "Run the GUI crash-isolation drill: an mshl GUI whose `update` runs in a worker domain survives an app crash",
    ) orelse false;
    const fontrescan_test = b.option(
        bool,
        "fontrescan-test",
        "Run the font-install drill: a font dropped into the fs fonts dir is picked up by fontsvc on rescan",
    ) orelse false;
    const gui_profile = b.option(
        []const u8,
        "gui-profile",
        "run-gui: which GUI profile to boot interactively (gui, guilogin, gtrust, gsession, gisession, gboom, guishell, editor, browser). Default gui.",
    ) orelse "gui";
    const net_test = b.option(
        bool,
        "net-test",
        "Run the networking demo: dual-stack TCP + allowlist views (use run-net)",
    ) orelse false;
    const fabric_test = b.option(
        bool,
        "fabric-test",
        "Run the multi-node fabric demo (use run-cluster)",
    ) orelse false;
    const update_test = b.option(
        bool,
        "update-test",
        "Run the update drill: a manifest and a kernel image applied to the boot partition the system started from (profile=update)",
    ) orelse false;
    const updkey_test = b.option(
        bool,
        "updkey-test",
        "Run the signed-update drill: an update service that holds a key takes its holder's manifest and refuses the rest (profile=updkey)",
    ) orelse false;
    const usb_test = b.option(
        bool,
        "usb-test",
        "Run the USB drill: a host controller's driver reads a keyboard's descriptors, then a device plugged in and pulled out over QMP (profile=usb)",
    ) orelse false;
    const firstboot_test = b.option(
        bool,
        "firstboot-test",
        "Run the first-boot drill: on a volume with no user the setup program makes the first one at its form; the login screen after it shows what was typed wrong and stays up, comes back when it ends, and signs that user in (profile=firstboot)",
    ) orelse false;
    const passform_test = b.option(
        bool,
        "passform-test",
        "Run the passphrase form's drill: the system volume's passphrase is chosen, refused and accepted at a trusted form on the screen (profile=passform)",
    ) orelse false;
    const usbhid_test = b.option(
        bool,
        "usbhid-test",
        "Run the USB keyboard and mouse drill: the class's two drivers, each given the host controller's interfaces of one protocol, read a mouse moved and a key typed over QMP (profile=usbhid)",
    ) orelse false;
    const install_test = b.option(
        bool,
        "install-test",
        "Run the installer drill: the SD card's boot partition installed onto an NVMe drive (profile=install), then a boot from that drive",
    ) orelse false;
    const serial_test = b.option(
        bool,
        "serial-test",
        "Run the serial-console drill: msh on the platform's UART (a userspace PL011 driver), its filesystem on the memory disk; boot with profile=serial",
    ) orelse false;
    const shell_test = b.option(
        bool,
        "shell-test",
        "Boot the developer shell topology (use run-shell for a live console)",
    ) orelse false;
    const users_test = b.option(
        bool,
        "users-test",
        "Run the users drill: key identities, passphrase-unlocked sessions as domains, isolated homes, layered settings",
    ) orelse false;
    const login_test = b.option(
        bool,
        "login-test",
        "Run the login drill: two users log in on two consoles at once, each session an init instance with msh on its home",
    ) orelse false;
    const flogin_test = b.option(
        bool,
        "flogin-test",
        "Run the fabric-login drill: a login on node 2 with the user's record on node 1 (pair with profile=flogin node=1 / profile=fjoin node=2)",
    ) orelse false;
    const dot_test = b.option(
        bool,
        "dot-test",
        "Run the DNS-over-TLS drill: netsvc's resolver forwards through dotd over TLS to a canned DoT responder",
    ) orelse false;
    const web_test = b.option(
        bool,
        "web-test",
        "Run the web drill: the fixture servers (plain and TLS) answer a script's fetches over loopback by name",
    ) orelse false;
    const webpage_test = b.option(
        bool,
        "webpage-test",
        "Run the page-domain drill: a native host spawns page domains that load, paint, hover, click and dump the fixtures, and one that dies of its arena",
    ) orelse false;
    const jsrun_test = b.option(
        bool,
        "jsrun-test",
        "Run the JavaScript drill: a script runs programs in script domains and checks their values, output and errors",
    ) orelse false;
    const acid3_test = b.option(
        bool,
        "acid3-test",
        "Run the Acid3 drill: a page domain renders the Acid3 test (when fetched) and its score is printed",
    ) orelse false;
    const browser_test = b.option(
        bool,
        "browser-test",
        "Run the browser drill: the desktop's Web app opens a fixture page over loopback TLS in a page domain, a second tab, a page painting a fake address bar stays inside its rect, and logs out",
    ) orelse false;
    const rng_test = b.option(
        bool,
        "rng-test",
        "Run the entropy drill: virtio-rng driver seeds the kernel pool; getrandom fail-closed + policed",
    ) orelse false;

    // The architecture: one port under kernel/arch/<arch>/ selected at
    // comptime by kernel/arch.zig from the target; nothing of another
    // port is compiled. aarch64 is the first target (ROADMAP.md).
    const arch = b.option(std.Target.Cpu.Arch, "arch", "target architecture (aarch64, x86_64)") orelse .aarch64;
    if (arch != .aarch64 and arch != .x86_64) std.debug.panic("moss has no port for {s}", .{@tagName(arch)});
    if (require_kvm and (arch != .x86_64 or force_tcg))
        std.debug.panic("-Drequire-kvm needs -Darch=x86_64 without -Dtcg", .{});
    // The board (aarch64): what must be known before there is a
    // devicetree to ask — where RAM starts (so where the image runs) and
    // the console's UART. Written ahead of the port's linker script as
    // symbols; kernel/arch/aarch64/board.zig and the boot assembly read
    // them. The drills, the guest kernel and every `run` step are QEMU's
    // `virt`; `-Dboard=rpi5` changes the installed kernel only.
    const board = b.option(BoardId, "board", "aarch64 board the installed kernel is built for: virt (QEMU, default), rpi5 (Raspberry Pi 5: zig-out/bin/moss-kernel.bin is its kernel8.img)") orelse .virt;
    if (board != .virt and arch != .aarch64) std.debug.panic("-Dboard={s} needs -Darch=aarch64", .{@tagName(board)});
    const plain_script = b.path(b.fmt("kernel/arch/{s}/linker.ld", .{@tagName(arch)}));
    const linker_script = if (arch == .aarch64) boardScript(b, .virt) else plain_script;
    const board_script = if (arch == .aarch64) boardScript(b, board) else plain_script;
    // The kernel never touches FP/SIMD outside the scheduler's
    // hand-written save/restore stubs, so compiled kernel code must not
    // use those registers (no vector state on kernel paths). aarch64:
    // strict_align is NOT needed — all Zig code runs with the MMU on
    // (boot.zig enables it before kmain); only pre-MMU code, which is all
    // hand-written, aligned assembly, would fault on unaligned access to
    // Device-typed memory. The el2vmsa feature is assembler vocabulary for
    // the EL2 host (VTTBR/VTCR/HPFAR, the VMALLS12 invalidations); code
    // generation is unaffected. x86_64: no x87/SSE/AVX in the kernel,
    // soft float, FSGSBASE for the per-core pointer.
    const kernel_target = b.resolveTargetQuery(switch (arch) {
        .aarch64 => .{
            .cpu_arch = .aarch64,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_features_sub = std.Target.aarch64.featureSet(&.{ .fp_armv8, .neon }),
            .cpu_features_add = std.Target.aarch64.featureSet(&.{.el2vmsa}),
        },
        .x86_64 => .{
            .cpu_arch = .x86_64,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_features_sub = std.Target.x86.featureSet(&.{ .x87, .mmx, .sse, .sse2, .sse3, .ssse3, .sse4_1, .sse4_2, .avx, .avx2, .fma, .f16c }),
            .cpu_features_add = std.Target.x86.featureSet(&.{ .soft_float, .fsgsbase }),
        },
        else => unreachable,
    });
    // x86_64 links in the top 2 GB (the "kernel" model) and must not use
    // the red zone (interrupts land on the current stack).
    const kernel_code_model: std.builtin.CodeModel = if (arch == .x86_64) .kernel else .small;
    const kernel_red_zone: ?bool = if (arch == .x86_64) false else null;

    // Userspace gets the vector unit: trap.init sets CPACR_EL1.FPEN and
    // the scheduler saves/restores per-thread FP state, so user programs
    // build with NEON plus the AES instructions (hardware AES-XTS in
    // std.crypto; QEMU's cortex-a72 and HVF's host CPU both provide them).
    // (x86_64: SSE2 baseline plus AES; user programs are not yet built
    // for it — the runtime's syscall stubs are aarch64.)
    const user_target = b.resolveTargetQuery(switch (arch) {
        .aarch64 => .{
            .cpu_arch = .aarch64,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_features_add = std.Target.aarch64.featureSet(&.{.aes}),
        },
        .x86_64 => .{
            .cpu_arch = .x86_64,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_features_add = std.Target.x86.featureSet(&.{.aes}),
        },
        else => unreachable,
    });

    const shared_mod = b.createModule(.{
        .root_source_file = b.path("shared/lib.zig"),
    });
    // The devicetree parser: pure code the kernel reads its machine with
    // and dtsvc (userspace) enumerates devices with — one copy, reached
    // as `shared.dt` by both.
    shared_mod.addImport("dt", b.createModule(.{ .root_source_file = b.path("lib/dt.zig") }));
    // The seat's keymap: the action registry and the rich key event every
    // program reaches as `shared.keyboard`, and the layouts keysvc runs.
    shared_mod.addImport("keymap", b.createModule(.{ .root_source_file = b.path("lib/keymap.zig") }));

    // Static libraries (lib/): pure freestanding-safe modules — the locked
    // code-sharing model (no dynamic loader).
    const lib_mod = b.createModule(.{
        .root_source_file = b.path("lib/lib.zig"),
    });

    const build_opts = b.addOptions();
    build_opts.addOption(bool, "panic_test", panic_test);
    build_opts.addOption(bool, "fault_test", fault_test);
    build_opts.addOption(bool, "sched_test", sched_test);
    build_opts.addOption(bool, "domain_test", domain_test);
    build_opts.addOption(bool, "ipc_test", ipc_test);
    build_opts.addOption(bool, "init_test", init_test);
    build_opts.addOption(bool, "sandbox_test", sandbox_test);
    build_opts.addOption(bool, "flap_test", flap_test);
    build_opts.addOption(bool, "blk_test", blk_test);
    build_opts.addOption(bool, "gpu_test", gpu_test);
    build_opts.addOption(bool, "term_test", term_test);
    build_opts.addOption(bool, "input_test", input_test);
    build_opts.addOption(bool, "seat_test", seat_test);
    build_opts.addOption(bool, "gseat_test", gseat_test);
    build_opts.addOption(bool, "comp_test", comp_test);
    build_opts.addOption(bool, "focus_test", focus_test);
    build_opts.addOption(bool, "trust_test", trust_test);
    build_opts.addOption(bool, "readers_test", readers_test);
    build_opts.addOption(bool, "ptr_test", ptr_test);
    build_opts.addOption(bool, "pointer_test", pointer_test);
    build_opts.addOption(bool, "guiclick_test", guiclick_test);
    build_opts.addOption(bool, "fontscale_test", fontscale_test);
    build_opts.addOption(bool, "guishell_test", guishell_test);
    build_opts.addOption(bool, "guishellro_test", guishellro_test);
    build_opts.addOption(bool, "display_test", display_test);
    build_opts.addOption(bool, "largetext_test", largetext_test);
    build_opts.addOption(bool, "power_test", power_test);
    build_opts.addOption(bool, "restart_test", restart_test);
    build_opts.addOption(bool, "keptring_test", keptring_test);
    build_opts.addOption(bool, "notices_test", notices_test);
    build_opts.addOption(bool, "fabgui_test", fabgui_test);
    build_opts.addOption(bool, "fabsignal_test", fabsignal_test);
    build_opts.addOption(bool, "locale_test", locale_test);
    build_opts.addOption(bool, "localeupd_test", localeupd_test);
    build_opts.addOption(bool, "dnsfilter_test", dnsfilter_test);
    build_opts.addOption(bool, "sitecheck_test", sitecheck_test);
    build_opts.addOption(bool, "bench_test", bench_test);
    build_opts.addOption(bool, "desktop_test", desktop_test);
    build_opts.addOption(bool, "topbar_test", topbar_test);
    build_opts.addOption(bool, "dock_test", dock_test);
    build_opts.addOption(bool, "listdemo_test", listdemo_test);
    build_opts.addOption(bool, "explorer_test", explorer_test);
    build_opts.addOption(bool, "activity_test", activity_test);
    build_opts.addOption(bool, "console_test", console_test);
    build_opts.addOption(bool, "help_test", help_test);
    build_opts.addOption(bool, "updgui_test", updgui_test);
    build_opts.addOption(bool, "nodes_test", nodes_test);
    build_opts.addOption(bool, "nodevm_test", nodevm_test);
    build_opts.addOption(bool, "netconf_test", netconf_test);
    build_opts.addOption(bool, "browse_test", browse_test);
    build_opts.addOption(bool, "netbrowse_test", netbrowse_test);
    build_opts.addOption(bool, "webfab_test", webfab_test);
    build_opts.addOption(bool, "webexit_test", webexit_test);
    build_opts.addOption(bool, "sysvol_test", sysvol_test);
    build_opts.addOption(bool, "cascade_test", cascade_test);
    build_opts.addOption(bool, "terminal_test", terminal_test);
    build_opts.addOption(bool, "editor_test", editor_test);
    build_opts.addOption(bool, "gui_test", gui_test);
    build_opts.addOption(bool, "guilogin_test", guilogin_test);
    build_opts.addOption(bool, "gtrust_test", gtrust_test);
    build_opts.addOption(bool, "gsession_test", gsession_test);
    build_opts.addOption(bool, "lconsole_test", lconsole_test);
    build_opts.addOption(bool, "gisession_test", gisession_test);
    build_opts.addOption(bool, "gboom_test", gboom_test);
    build_opts.addOption(bool, "fontrescan_test", fontrescan_test);
    build_opts.addOption(bool, "smmu_test", smmu_test);
    build_opts.addOption(bool, "vm_test", vm_test);
    build_opts.addOption(bool, "guest_test", guest_test);
    build_opts.addOption(bool, "vmnode_test", vmnode_test);
    build_opts.addOption(bool, "pan_test", pan_test);
    build_opts.addOption(bool, "cpu_test", cpu_test);
    build_opts.addOption(bool, "guest_kernel", false);
    build_opts.addOption(bool, "fs_test", fs_test);
    build_opts.addOption(bool, "net_test", net_test);
    build_opts.addOption(bool, "fabric_test", fabric_test);
    build_opts.addOption(bool, "shell_test", shell_test);
    build_opts.addOption(bool, "serial_test", serial_test);
    build_opts.addOption(bool, "install_test", install_test);
    build_opts.addOption(bool, "update_test", update_test);
    build_opts.addOption(bool, "updkey_test", updkey_test);
    build_opts.addOption(bool, "usb_test", usb_test);
    build_opts.addOption(bool, "usbhid_test", usbhid_test);
    build_opts.addOption(bool, "firstboot_test", firstboot_test);
    build_opts.addOption(bool, "passform_test", passform_test);
    build_opts.addOption(bool, "rng_test", rng_test);
    build_opts.addOption(bool, "users_test", users_test);
    build_opts.addOption(bool, "login_test", login_test);
    build_opts.addOption(bool, "flogin_test", flogin_test);
    build_opts.addOption(bool, "dot_test", dot_test);
    build_opts.addOption(bool, "web_test", web_test);
    build_opts.addOption(bool, "webpage_test", webpage_test);
    build_opts.addOption(bool, "browser_test", browser_test);
    build_opts.addOption(bool, "jsrun_test", jsrun_test);
    build_opts.addOption(bool, "acid3_test", acid3_test);

    const kernel_mod = b.createModule(.{
        .root_source_file = b.path("kernel/main.zig"),
        .target = kernel_target,
        .optimize = optimize,
        .code_model = kernel_code_model,
        .red_zone = kernel_red_zone,
    });
    kernel_mod.addImport("shared", shared_mod);
    kernel_mod.addOptions("build_options", build_opts);

    // User programs: freestanding flat MOSS images. Each becomes an
    // img/<name> entry of the boot archive (the ONE blob the kernel embeds);
    // the kernel holds no image table, so nothing here is order-coupled —
    // a program is listed here and in the shared.ImageId catalog, by name.
    const user_progs = [_]struct { name: []const u8, src: []const u8 }{
        .{ .name = "hello", .src = "user/hello.zig" },
        .{ .name = "pingpong", .src = "user/pingpong.zig" },
        .{ .name = "root", .src = "user/root.zig" },
        .{ .name = "init", .src = "user/init.zig" },
        .{ .name = "services", .src = "user/services.zig" },
        .{ .name = "sandbox", .src = "user/sandbox.zig" },
        .{ .name = "blk", .src = "user/blk.zig" },
        .{ .name = "fs", .src = "user/fs.zig" },
        .{ .name = "net", .src = "user/net.zig" },
        .{ .name = "fabric", .src = "user/fabric.zig" },
        .{ .name = "cons", .src = "user/cons.zig" },
        .{ .name = "shell", .src = "user/shell.zig" },
        .{ .name = "rng", .src = "user/rng.zig" },
        .{ .name = "ps", .src = "user/ps.zig" },
        .{ .name = "ls", .src = "user/ls.zig" },
        .{ .name = "vmm", .src = "user/vmm.zig" },
        .{ .name = "pcisvc", .src = "user/pcisvc.zig" },
        .{ .name = "users", .src = "user/users.zig" },
        .{ .name = "mshrun", .src = "user/mshrun.zig" },
        .{ .name = "dnsd", .src = "user/dnsd.zig" },
        .{ .name = "clock", .src = "user/clock.zig" },
        .{ .name = "dotd", .src = "user/dotd.zig" },
        .{ .name = "gpusvc", .src = "user/gpusvc.zig" },
        .{ .name = "gpucli", .src = "user/gpucli.zig" },
        .{ .name = "term", .src = "user/term.zig" },
        .{ .name = "inputsvc", .src = "user/inputsvc.zig" },
        .{ .name = "gsh", .src = "user/gsh.zig" },
        .{ .name = "compcli", .src = "user/compcli.zig" },
        .{ .name = "focuscli", .src = "user/focuscli.zig" },
        .{ .name = "ptrcli", .src = "user/ptrcli.zig" },
        .{ .name = "fontpush", .src = "user/fontpush.zig" },
        .{ .name = "trustcli", .src = "user/trustcli.zig" },
        .{ .name = "readercli", .src = "user/readercli.zig" },
        .{ .name = "fontsvc", .src = "user/fontsvc.zig" },
        .{ .name = "fontcli", .src = "user/fontcli.zig" },
        .{ .name = "localeupd", .src = "user/localeupd.zig" },
        .{ .name = "localesvc", .src = "user/localesvc.zig" },
        .{ .name = "clipsvc", .src = "user/clipsvc.zig" },
        .{ .name = "medit", .src = "user/medit.zig" },
        .{ .name = "mshcheck", .src = "user/mshcheck.zig" },
        .{ .name = "filepicker", .src = "user/filepicker.zig" },
        .{ .name = "chooser", .src = "user/chooser.zig" },
        .{ .name = "webpage", .src = "user/webpage.zig" },
        .{ .name = "webpagecli", .src = "user/webpagecli.zig" },
        .{ .name = "webnode", .src = "user/webnode.zig" },
        .{ .name = "webexit", .src = "user/webexit.zig" },
        .{ .name = "jsrun", .src = "user/jsrun.zig" },
        .{ .name = "uart", .src = "user/uart.zig" },
        .{ .name = "ramblk", .src = "user/ramblk.zig" },
        .{ .name = "rng200", .src = "user/rng200.zig" },
        .{ .name = "thermal", .src = "user/thermal.zig" },
        .{ .name = "bench", .src = "user/bench.zig" },
        .{ .name = "dtsvc", .src = "user/dtsvc.zig" },
        .{ .name = "rp1pins", .src = "user/rp1pins.zig" },
        .{ .name = "pciebrcm", .src = "user/pciebrcm.zig" },
        .{ .name = "rp1clocks", .src = "user/rp1clocks.zig" },
        .{ .name = "parts", .src = "user/parts.zig" },
        .{ .name = "partdrill", .src = "user/partdrill.zig" },
        .{ .name = "sdhci", .src = "user/sdhci.zig" },
        .{ .name = "unlock", .src = "user/unlock.zig" },
        .{ .name = "nvme", .src = "user/nvme.zig" },
        .{ .name = "brcmreset", .src = "user/brcmreset.zig" },
        .{ .name = "sysinstall", .src = "user/sysinstall.zig" },
        .{ .name = "sysupdate", .src = "user/sysupdate.zig" },
        .{ .name = "socpins", .src = "user/socpins.zig" },
        .{ .name = "vcfw", .src = "user/vcfw.zig" },
        .{ .name = "xhci", .src = "user/xhci.zig" },
        .{ .name = "usbhid", .src = "user/usbhid.zig" },
        .{ .name = "keysvc", .src = "user/keysvc.zig" },
        .{ .name = "passform", .src = "user/passform.zig" },
        .{ .name = "pictures", .src = "user/pictures.zig" },
        .{ .name = "logkeep", .src = "user/logkeep.zig" },
        .{ .name = "noticesvc", .src = "user/noticesvc.zig" },
        .{ .name = "noticehub", .src = "user/noticehub.zig" },
        .{ .name = "hublink", .src = "user/hublink.zig" },
        .{ .name = "hvsprobe", .src = "user/hvsprobe.zig" },
        .{ .name = "hvsdrv", .src = "user/hvsdrv.zig" },
        .{ .name = "sitecheck", .src = "user/sitecheck.zig" },
        .{ .name = "sitefix", .src = "user/sitefix.zig" },
        .{ .name = "memprobe", .src = "user/memprobe.zig" },
    };
    // The boot archive is packed at build time by tools/mkmarc from the
    // program images plus the literal boot files below, laid out per the
    // standard hierarchy (identity in etc/, boot config in conf/, images
    // in img/).

    // The mshl tools: mshfmt, mshlint and mshls. mshfmt is on the
    // tree-sitter grammar's generated parser and the tree-sitter runtime
    // the host provides (`brew install tree-sitter`; -Dtree-sitter=PREFIX
    // elsewhere), and mshls formats with it; mshlint is the lint library
    // (lib/lint.zig, on mshl's own parser) and needs no runtime. Their
    // own steps and tests, outside the gate: host tooling, not the OS.
    // `fmt-test` checks every .msh under boot/ is formatted; `lint-test`
    // that every one lints clean; `ls-test` is the server's own tests.
    // The runtime's prefix: Homebrew's on macOS, the system's elsewhere;
    // the static archive when the prefix has one, else the shared library
    // the linker finds under that prefix (a distro's libtree-sitter.so).
    const ts_prefix = b.option([]const u8, "tree-sitter", "prefix of the tree-sitter runtime (include/, lib/)") orelse
        (if (builtin.os.tag == .macos) "/opt/homebrew/opt/tree-sitter" else "/usr");
    const ts_static = b.fmt("{s}/lib/libtree-sitter.a", .{ts_prefix});
    const ts_have_static = if (std.Io.Dir.cwd().access(b.graph.io, ts_static, .{})) true else |_| false;
    {
        const tree_mod = b.createModule(.{
            .root_source_file = b.path("tools/mshtree.zig"),
            .target = host_target,
            .optimize = .Debug,
            .link_libc = true,
        });
        tree_mod.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{ts_prefix}) });
        tree_mod.addCSourceFile(.{ .file = b.path("tools/tree-sitter-mshl/src/parser.c"), .flags = &.{"-std=c11"} });
        tree_mod.addIncludePath(b.path("tools/tree-sitter-mshl/src"));
        if (ts_have_static) {
            tree_mod.addObjectFile(.{ .cwd_relative = ts_static });
        } else {
            tree_mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{ts_prefix}) });
            tree_mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib64", .{ts_prefix}) });
            tree_mod.linkSystemLibrary("tree-sitter", .{});
        }
        const mshl_mod = b.createModule(.{ .root_source_file = b.path("lib/mshl.zig"), .target = host_target, .optimize = .Debug });
        // The lint reads the application-metadata vocabulary from the
        // same shared module init parses it with, so the two cannot drift.
        const shared_host_mod = b.createModule(.{ .root_source_file = b.path("shared/lib.zig"), .target = host_target, .optimize = .Debug });
        shared_host_mod.addImport("keymap", b.createModule(.{ .root_source_file = b.path("lib/keymap.zig"), .target = host_target, .optimize = .Debug }));
        const toolModule = struct {
            fn make(bb: *std.Build, name: []const u8, tgt: std.Build.ResolvedTarget, imports: []const std.Build.Module.Import) *std.Build.Module {
                return bb.createModule(.{
                    .root_source_file = bb.path(bb.fmt("tools/{s}.zig", .{name})),
                    .target = tgt,
                    .optimize = .Debug,
                    .link_libc = true,
                    .imports = imports,
                });
            }
        }.make;
        // The lint library (lib/lint.zig), the same the Editor's checker
        // runs, with the completion library inside it (`.complete`: the
        // shell's and the Editor's), so that lib/complete.zig is in one
        // module of the tools'. Neither imports an interpreter of its own;
        // a tool makes their analyses with `For(mshl)`.
        const lintlib_mod = b.createModule(.{ .root_source_file = b.path("lib/lint.zig"), .target = host_target, .optimize = .Debug });
        const base_imports = [_]std.Build.Module.Import{ .{ .name = "mshl", .module = mshl_mod }, .{ .name = "shared", .module = shared_host_mod }, .{ .name = "mshlintlib", .module = lintlib_mod } };
        const fmt_mod = toolModule(b, "mshfmt", host_target, &(base_imports ++ [_]std.Build.Module.Import{.{ .name = "mshtree", .module = tree_mod }}));
        const lint_mod = toolModule(b, "mshlint", host_target, &base_imports);
        const ls_mod = toolModule(b, "mshls", host_target, &(base_imports ++ [_]std.Build.Module.Import{ .{ .name = "mshtree", .module = tree_mod }, .{ .name = "mshfmt", .module = fmt_mod }, .{ .name = "mshlint", .module = lint_mod } }));
        const Tool = struct { name: []const u8, mod: *std.Build.Module, step: []const u8, test_step: []const u8, over_tree: ?[]const []const u8, what: []const u8, runtime: bool };
        for ([_]Tool{
            .{ .name = "mshfmt", .mod = fmt_mod, .step = "fmt", .test_step = "fmt-test", .over_tree = &.{"--check"}, .what = "the mshl formatter", .runtime = true },
            .{ .name = "mshlint", .mod = lint_mod, .step = "lint", .test_step = "lint-test", .over_tree = &.{}, .what = "the mshl lint", .runtime = false },
            .{ .name = "mshls", .mod = ls_mod, .step = "ls", .test_step = "ls-test", .over_tree = null, .what = "the mshl language server", .runtime = true },
        }) |t| {
            const exe = b.addExecutable(.{ .name = t.name, .root_module = t.mod });
            const step = b.step(t.step, b.fmt("build {s}, {s}{s}", .{ t.name, t.what, if (t.runtime) " (needs the tree-sitter runtime)" else "" }));
            step.dependOn(&b.addInstallArtifact(exe, .{}).step);
            const tests = b.addTest(.{ .root_module = t.mod });
            const test_step = b.step(t.test_step, if (t.over_tree != null) b.fmt("{s}'s own tests, then {s} over every .msh under boot/", .{ t.name, t.name }) else b.fmt("{s}'s own tests", .{t.name}));
            test_step.dependOn(&b.addRunArtifact(tests).step);
            if (t.over_tree) |args| {
                const over_tree = b.addRunArtifact(exe);
                over_tree.addArgs(args);
                for (mshFiles(b)) |f| over_tree.addFileArg(b.path(f));
                test_step.dependOn(&over_tree.step);
            }
        }
    }

    // The documentation's site: docs/*.md through the reader the
    // system's own `help` uses, into zig-out/site (tools/docsite.zig).
    // `-Ddocs-repo=URL` is where "the source of this page" points.
    {
        const docs_repo = b.option([]const u8, "docs-repo", "the repository's address, for the site's links to sources") orelse "https://github.com/mylanconnolly/moss";
        const docsite = b.addExecutable(.{
            .name = "docsite",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/docsite.zig"),
                .target = host_target,
                .optimize = .Debug,
                .imports = &.{.{ .name = "markdown", .module = b.createModule(.{ .root_source_file = b.path("lib/markdown.zig"), .target = host_target, .optimize = .Debug }) }},
            }),
        });
        const site = b.addRunArtifact(docsite);
        site.has_side_effects = true;
        site.addArgs(&.{ b.pathFromRoot("zig-out/site"), docs_repo });
        for (docPages(b, "docs")) |f| site.addFileArg(b.path(b.fmt("docs/{s}", .{f})));
        for (docPages(b, "docs/commands")) |f| site.addFileArg(b.path(b.fmt("docs/commands/{s}", .{f})));
        b.step("docs", "Build the documentation's site from docs/*.md into zig-out/site").dependOn(&site.step);
    }

    // The command reference's keeper (tools/cmdref.zig): every command
    // msh can run has a page under docs/commands/, and its synopsis is
    // the signature the programs are built with. The tool imports the
    // command families' own sources for that, built for the host (only
    // their signature tables are reached). `zig build cmdref` writes
    // the synopses and the index; the check is part of `zig build test`.
    {
        const host_shared = b.createModule(.{ .root_source_file = b.path("shared/lib.zig"), .target = host_target, .optimize = .Debug });
        host_shared.addImport("keymap", b.createModule(.{ .root_source_file = b.path("lib/keymap.zig"), .target = host_target, .optimize = .Debug }));
        const host_lib = b.createModule(.{ .root_source_file = b.path("lib/lib.zig"), .target = host_target, .optimize = .Debug });
        const cmdref_mod = b.createModule(.{
            .root_source_file = b.path("tools/cmdref.zig"),
            .target = host_target,
            .optimize = .Debug,
            .imports = &.{.{ .name = "mosslib", .module = host_lib }},
        });
        cmdref_mod.addImport("cmds", b.createModule(.{
            .root_source_file = b.path("user/cmdsigs.zig"),
            .target = host_target,
            .optimize = .Debug,
            .imports = &.{ .{ .name = "shared", .module = host_shared }, .{ .name = "mosslib", .module = host_lib } },
        }));
        const cmdref = b.addExecutable(.{ .name = "cmdref", .root_module = cmdref_mod });
        const cmdref_write = b.addRunArtifact(cmdref);
        cmdref_write.has_side_effects = true;
        cmdref_write.addArgs(&.{ "write", b.pathFromRoot(".") });
        b.step("cmdref", "Write the command reference's synopses and index from the commands' signatures").dependOn(&cmdref_write.step);
        const cmdref_check = b.addRunArtifact(cmdref);
        cmdref_check.has_side_effects = true;
        cmdref_check.addArgs(&.{ "check", b.pathFromRoot(".") });
        b.step("cmdref-check", "Check the command reference against the commands' signatures").dependOn(&cmdref_check.step);
    }

    const mkmarc = b.addExecutable(.{
        .name = "mkmarc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mkmarc.zig"),
            .target = host_target,
            .optimize = .Debug,
        }),
    });
    // The publisher's tool: makes an update key, says its public half,
    // signs a manifest (tools/rpi5-update.sh drives it).
    const updatesign = b.addExecutable(.{
        .name = "moss-updatesign",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/updatesign.zig"),
            .target = host_target,
            .optimize = .Debug,
        }),
    });
    updatesign.root_module.addImport("updatesig", b.createModule(.{ .root_source_file = b.path("lib/updatesig.zig"), .target = host_target, .optimize = .Debug }));
    b.step("updatesign", "Build moss-updatesign: an update key made, its public half, a manifest signed").dependOn(&b.addInstallArtifact(updatesign, .{}).step);
    // The gate's DNS-over-TLS server: a host tool QEMU spawns per
    // connection, moss's own TLS server (lib/tls.zig) over stdio.
    const host_lib_mod = b.createModule(.{
        .root_source_file = b.path("lib/lib.zig"),
        .target = host_target,
        .optimize = .Debug,
    });
    const dot_responder = b.addExecutable(.{
        .name = "dot-responder",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/dot-responder.zig"),
            .target = host_target,
            .optimize = .Debug,
        }),
    });
    dot_responder.root_module.addImport("mosslib", host_lib_mod);
    b.installArtifact(dot_responder);
    // The web drills' slow server (`tools/delay-responder.zig`): QEMU
    // spawns it per connection, so requests side by side are answered
    // side by side, each 200 ms late.
    const delay_responder = b.addExecutable(.{
        .name = "delay-responder",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/delay-responder.zig"),
            .target = host_target,
            .optimize = .Debug,
        }),
    });
    b.installArtifact(delay_responder);

    // cldrgen: distill third_party/cldr projections into assets/locale/cldr.db.
    // Run offline (`zig build cldrgen`) to regenerate the vendored blob after a
    // CLDR refresh; the gate just bundles the committed output.
    const cldrgen = b.addExecutable(.{
        .name = "cldrgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/cldrgen.zig"),
            .target = host_target,
            .optimize = .Debug,
        }),
    });
    cldrgen.root_module.addImport("mosslib", host_lib_mod);
    b.installArtifact(cldrgen);
    const cldrgen_run = b.addRunArtifact(cldrgen);
    cldrgen_run.addArgs(&.{ "assets/locale/cldr.db", "third_party/cldr", "en-US", "de-DE", "fr-FR", "ja-JP" });
    b.step("cldrgen", "Regenerate assets/locale/cldr.db from third_party/cldr").dependOn(&cldrgen_run.step);
    // kbdgen: the keyboard layouts and Compose table, from
    // third_party/xkeyboard-config, xorgproto and libX11, into assets/keyboard/layouts.db (and the host
    // test's golden values). Offline, like cldrgen: commit what it writes.
    const kbdgen = b.addExecutable(.{
        .name = "kbdgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/kbdgen.zig"),
            .target = host_target,
            .optimize = .Debug,
            .imports = &.{.{ .name = "keymap", .module = b.createModule(.{ .root_source_file = b.path("lib/keymap.zig"), .target = host_target, .optimize = .Debug }) }},
        }),
    });
    const kbdgen_run = b.addRunArtifact(kbdgen);
    kbdgen_run.addArgs(&.{ "assets/keyboard/layouts.db", "third_party/xkeyboard-config/symbols", "third_party/xorgproto/keysymdef.h", "third_party/libX11", "lib/testdata/keyboard-golden.txt" });
    b.step("kbdgen", "Regenerate assets/keyboard/layouts.db from third_party/xkeyboard-config, xorgproto and libX11").dependOn(&kbdgen_run.step);

    const pack = b.addRunArtifact(mkmarc);
    const marc_out = pack.addOutputFileArg("bootfs.marc");
    // What this build is, for the system to say and for an update to be
    // compared with (`conf/build.msh`): the board it is for, a version
    // for people, and a number that only grows (the build's time, in
    // seconds), which is the order of two builds. A plain `zig build`
    // is "dev", build 1, so that the gate's images do not change with
    // the clock; the scripts that make an image for a machine pass the
    // real ones (-Dbuild-version, -Dbuild-stamp).
    const build_version = b.option([]const u8, "build-version", "This build's version, for conf/build.msh (default: dev)") orelse "dev";
    const build_stamp = b.option(u64, "build-stamp", "This build's time in seconds, for conf/build.msh: the order of two builds (default: 1)") orelse 1;
    const build_board: []const u8 = if (arch == .aarch64) @tagName(board) else "pc";
    const build_id = b.addWriteFiles().add("build.msh", b.fmt("{{ board: \"{s}\", version: \"{s}\", build: {d} }}\n", .{ build_board, build_version, build_stamp }));
    // The guest kernel's archive: the same tree minus the guest kernel
    // itself (which the host archive carries as img/moss-guest).
    const pack_guest = b.addRunArtifact(mkmarc);
    const marc_guest_out = pack_guest.addOutputFileArg("bootfs-guest.marc");
    pack.addPrefixedFileArg("conf/build.msh=", build_id);
    pack_guest.addPrefixedFileArg("conf/build.msh=", build_id);
    // Whose updates this build takes (`conf/update.key`, which the
    // update service is given): the public half of the key its
    // publisher signs manifests with (-Dupdate-key, 64 hex digits), or,
    // built without one, the statement that it takes unsigned updates.
    // Beside it the drill's key, which the service is given under the
    // drill's boot profile and no other (`lib/updatesig.zig`: its
    // private half is in the source, so it vouches for nothing).
    const updatesig = @import("lib/updatesig.zig");
    const update_key = b.option([]const u8, "update-key", "The public key (64 hex digits) this build's updates must be signed by; without it the build takes unsigned updates");
    if (update_key) |k| {
        if (updatesig.parseHex32(k) == null) std.debug.panic("-Dupdate-key takes a public key as 64 hex digits, not \"{s}\"", .{k});
    }
    const trust_files = b.addWriteFiles();
    const update_trust = trust_files.add("update.key", if (update_key) |k|
        b.fmt("{{ updates: \"signed\", key: \"{s}\" }}\n", .{k})
    else
        "{ updates: \"unsigned\" }\n");
    const drill_trust = trust_files.add("update-drill.key", b.fmt("{{ updates: \"signed\", key: \"{s}\" }}\n", .{std.fmt.bytesToHex(updatesig.publicOf(updatesig.drill_seed).?, .lower)}));
    pack.addPrefixedFileArg("conf/update.key=", update_trust);
    pack_guest.addPrefixedFileArg("conf/update.key=", update_trust);
    pack.addPrefixedFileArg("conf/update-drill.key=", drill_trust);
    pack_guest.addPrefixedFileArg("conf/update-drill.key=", drill_trust);
    // The boot tree: boot/ in the repo, laid out as the archive serves it
    // (etc/ identity, conf/ boot configuration: unit files under
    // conf/units/, test key material beside them).
    for ([_][]const u8{
        "etc/motd",                          "etc/version",
        "conf/fs.key",                       "conf/fabric/root.seed",
        "conf/units/rngd.msh",               "conf/units/blk.msh",
        "conf/units/fs.msh",                 "conf/units/net.msh",
        "conf/units/fabroot.msh",            "conf/units/fabsvc.msh",
        "conf/units/cons.msh",               "conf/units/msh.msh",
        "conf/units/logsvc.msh",             "conf/units/greeter.msh",
        "conf/units/ps.msh",                 "conf/units/ls.msh",
        "conf/units/net-cluster.msh",        "conf/units/blk-drill.msh",
        "conf/units/fs-alice.msh",           "conf/units/fs-bob.msh",
        "conf/units/fs-churn.msh",           "conf/units/fs-churn2.msh",
        "conf/units/net-echosrv.msh",        "conf/units/net-echocli.msh",
        "conf/units/net-boxed.msh",          "conf/msh/startup.msh",
        "conf/units/guest-hello.msh",        "conf/units/usersvc.msh",
        "conf/units/apply.msh",              "conf/units/users-drill.msh",
        "conf/system.msh",                   "conf/units/cons1.msh",
        "conf/units/usersvc-login.msh",      "conf/session/msh.msh",
        "conf/units/usersvc-flogin.msh",     "conf/units/usersvc-fjoin.msh",
        "conf/units/mshrun.msh",             "conf/units/script-hello.msh",
        "scripts/hello.msh",                 "conf/units/net-script.msh",
        "scripts/net-drill.msh",             "conf/units/fab-script.msh",
        "scripts/fab-drill.msh",             "conf/net.msh",
        "conf/net-cluster.msh",              "conf/units/dnsd.msh",
        "conf/units/dnsd-cluster.msh",       "conf/dns.msh",
        "conf/units/clock.msh",              "conf/clock.msh",
        "conf/units/clock-cluster.msh",      "conf/clock-cluster.msh",
        "conf/units/dotd.msh",               "conf/dot.msh",
        "conf/units/dot-script.msh",         "scripts/dot-drill.msh",
        "conf/units/webfix.msh",             "scripts/webfix.msh",
        "conf/units/acid3-script.msh",       "scripts/acid3-drill.msh",
        "conf/units/webfix-tls.msh",         "scripts/webfix-tls.msh",
        "conf/units/webfix-std.msh",         "conf/units/webfix-tls-std.msh",
        "conf/units/web-script.msh",         "scripts/web-drill.msh",
        "conf/units/jsrun-script.msh",       "scripts/jsrun-drill.msh",
        "conf/units/webpagecli.msh",         "conf/units/usersvc-browser.msh",
        "conf/units/gui-browser.msh",        "conf/sessiongui/browser.msh",
        "scripts/browser.msh",               "web/spoof.html",
        "web/form.html",                     "web/notes.txt",
        "web/scroll.html",                   "web/anim.html",
        "web/images.html",                   "web/linked.html",
        "web/linked.css",                    "web/css/imported.css",
        "web/img/solid.png",                 "web/img/grad.jpg",
        "web/img/blue.gif",                  "web/img/prog.jpg",
        "web/img/plexserif.woff",            "web/index.html",
        "web/about.html",                    "web/app.html",
        "web/app.js",                        "web/churn.html",
        "web/mod.js",                        "web/mod2.js",
        "web/hello.txt.gz",                  "scripts/worker-demo.msh",
        "web/visits.html",                   "web/long.html",
        "web/signin.html",                   "web/account.js",
        "web/busy.html",                     "web/wheel.html",
        "web/hungry.html",
        "web/hop.html",                      "web/glass.html",
        "web/pinned.html",
        "web/entry.html",                    "web/landed.html",
        "web/keys.html",
        "web/components.html",               "web/components.js",
        "web/components-style.js",           "web/feed.html",
        "web/portal.html",                   "web/portal.js",
        "web/img/sprite.svg",                "web/scripts.html",
        "web/families.html",                "web/feedpart.html",
        "web/feedpad.html",
        "web/frames.html",                   "web/widget.html",
        "web/frameclick.html",               "web/framebtn.html",
        "web/framepics.html",                "web/framepic.html",
        "conf/units/svc-pub.msh",           "scripts/svc-pub.msh",
        "conf/units/doubler.msh",            "scripts/doubler.msh",
        "conf/units/gpusvc.msh",             "conf/units/gpucli.msh",
        "conf/units/term.msh",               "conf/units/inputsvc.msh",
        "conf/units/kbd.msh",                "conf/units/termsvc.msh",
        "conf/units/gsh.msh",                "conf/units/gshell.msh",
        "conf/units/compcli.msh",            "conf/units/compositor.msh",
        "conf/units/focuscli.msh",           "conf/units/trust-greeter.msh",
        "conf/units/trust-fake.msh",         "conf/trust.token",
        "conf/units/readers-reader.msh",     "conf/units/readers-mover.msh",
        "conf/units/gui-demo.msh",           "scripts/gui-demo.msh",
        "conf/units/gui-listdemo.msh",       "scripts/listdemo.msh",
        "conf/units/gui-explorer.msh",       "scripts/explorer.msh",
        "conf/units/browse.msh",             "scripts/activity.msh",
        "conf/units/gui-activity.msh",       "scripts/netconf.msh",
        "conf/units/netconf-script.msh",     "conf/sessiongui/activity.msh",
        "scripts/browse.msh",                "scripts/console.msh",
        "conf/units/gui-console.msh",        "conf/sessiongui/console.msh",
        "scripts/nodes.msh",                 "conf/units/gui-nodes.msh",
        "conf/sessiongui/nodes.msh",         "conf/units/vmnode.msh",
        "conf/units/gui-nodevm.msh",         "conf/units/browse-client.msh",
        "scripts/browse-cli.msh",            "conf/units/gui-netbrowse.msh",
        "conf/units/webnode.msh",            "conf/units/usersvc-webfab.msh",
        "conf/units/gui-webfab.msh",         "conf/units/webfix-cluster.msh",
        "conf/units/webexit.msh",            "conf/units/cascade-a.msh",
        "scripts/win-mid.msh",               "conf/units/cascade-b.msh",
        "conf/units/gui-term.msh",           "conf/units/gui-tshell.msh",
        "conf/units/gui-login.msh",          "scripts/gui-login.msh",
        "conf/units/gui-tlogin.msh",         "scripts/gui-tlogin.msh",
        "conf/units/gui-session.msh",        "scripts/screen-down.msh",
        "scripts/screen-login.msh",          "scripts/first-boot.msh",
        "conf/units/first-boot.msh",         "conf/units/first-boot-drill.msh",
        "conf/units/first-login-drill.msh",  "conf/units/usersvc-first.msh",
        "conf/units/screen-pass.msh",        "conf/units/pass-drill.msh",
        "conf/units/pass-check.msh",         "conf/units/usersvc-gui.msh",
        "conf/units/login-console.msh",      "scripts/lconsole.msh",
        "conf/units/gui-isession.msh",       "conf/units/gui-boom.msh",
        "scripts/gui-boom.msh",              "conf/units/fontsvc.msh",
        "conf/font.msh",                     "conf/units/fontsvc-fs.msh",
        "conf/units/fontcli.msh",            "conf/units/ptr-drill.msh",
        "conf/units/ptr.msh",                "conf/units/compositor-ptr.msh",
        "conf/units/ptrcli.msh",             "conf/units/gui-click.msh",
        "conf/units/fontpush.msh",           "conf/userscale.msh",
        "conf/units/usersvc-guishell.msh",   "conf/units/gui-guishell.msh",
        "conf/units/fabgui-app.msh",         "scripts/fabgui.msh",
        "conf/units/fabsig.msh",             "conf/units/fabsigtx.msh",
        "scripts/fabsig-wait.msh",           "scripts/fabsig-send.msh",
        "conf/units/fabname.msh",            "scripts/fabname.msh",
        "conf/units/netroute.msh",           "scripts/netroute.msh",
        "conf/units/locale-drill.msh",       "scripts/locale-drill.msh",
        "conf/units/localeupd.msh",          "conf/locale.msh",
        "conf/units/sitecheck.msh",          "conf/units/sitefix.msh",
        "conf/units/sitecheck-ask.msh",      "scripts/sitecheck-ask.msh",
        "conf/units/sitecheck-drill.msh",    "scripts/sitecheck-drill.msh",
        "conf/units/bench.msh",              "conf/units/benchboot.msh",
        "conf/units/bench-drill.msh",        "conf/units/benchjs.msh",
        "conf/sitecheck/lists.msh",          "conf/sitecheck/drill/lists.msh",
        "conf/units/dnsfilter.msh",          "scripts/dnsfilter.msh",
        "conf/keyboard.msh",                 "conf/keyboard-drill.msh",
        "conf/keyboard-signin.msh",          "conf/keyboard-browser.msh",
        "conf/units/keys-shell.msh",          "conf/units/keys-bar.msh",
        "conf/units/keys-notices.msh",
        "conf/units/localesvc.msh",          "conf/units/clipsvc.msh",
        "conf/units/win-alpha.msh",          "conf/units/win-beta.msh",
        "scripts/win-alpha.msh",             "scripts/win-beta.msh",
        "conf/units/topbar.msh",             "scripts/topbar.msh",
        "conf/units/dock.msh",               "scripts/dock.msh",
        "conf/sessiongui/topbar.msh",        "scripts/dtopbar.msh",
        "conf/sessiongui/dock.msh",          "scripts/ddock.msh",
        "conf/sessiongui/settings.msh",      "conf/sessiongui/win-demo.msh",
        "conf/sessiongui/explorer.msh",      "conf/sessiongui/sterm.msh",
        "conf/sessiongui/terminal.msh",      "conf/sessiongui/clipsvc.msh",
        "scripts/demo.msh",                  "scripts/gui-shell.msh",
        "conf/skel/font.msh",                "conf/sessiongui/medit.msh",
        "conf/units/gui-medit.msh",          "conf/sessiongui/filepicker.msh",
        "conf/units/mshcheck.msh",           "conf/sessiongui/mshcheck.msh",
        "conf/sessiongui/pictures.msh",      "conf/sessiongui/picturebroker.msh",
        "scripts/pictures.msh",              "conf/sessiongui/help.msh",
        "scripts/help.msh",                  "conf/units/gui-help.msh",
        "scripts/calendar.msh",              "conf/sessiongui/calendar.msh",
        "scripts/users.msh",                 "conf/sessiongui/users.msh",
        "scripts/calculator.msh",            "conf/sessiongui/calculator.msh",
        "scripts/disks.msh",                 "conf/sessiongui/disks.msh",
        "scripts/permissions.msh",           "conf/sessiongui/permissions.msh",
        "scripts/softupdate.msh",            "conf/sessiongui/softupdate.msh",
        "conf/units/gui-softupdate.msh",     "conf/units/editor-filepicker.msh",
        "scripts/updcheck.msh",              "conf/sessiongui/updcheck.msh",
        "scripts/clock.msh",                 "conf/sessiongui/clockapp.msh",
        "conf/sessiongui/chooser.msh",       "conf/units/chooser.msh",
        "conf/units/uart.msh",               "conf/units/ramblk.msh",
        "conf/units/msh-serial.msh",         "conf/units/rng200.msh",
        "conf/units/rng200-dump.msh",        "conf/units/rp1-pins.msh",
        "conf/units/pcie-rp1.msh",           "conf/units/net-rp1.msh",
        "conf/net-rp1.msh",                  "conf/units/clock-rp1.msh",
        "conf/clock-rp1.msh",                "conf/units/thermal.msh",
        "conf/units/logkeep.msh",            "conf/units/logcheck.msh",
        "scripts/logcheck.msh",              "conf/units/keptcheck.msh",
        "scripts/keptcheck.msh",             "conf/sessiongui/noticesvc.msh",
        "conf/sessiongui/noticecheck.msh",   "scripts/noticecheck.msh",
        "conf/sessiongui/noticepress.msh",   "scripts/noticepress.msh",
        "conf/units/usersvc-notices.msh",    "conf/units/notices-door.msh",
        "scripts/notices-door.msh",          "conf/sessiongui/prefcheck.msh",
        "scripts/prefcheck.msh",             "conf/units/usersvc-noticeprefs.msh",
        "conf/units/noticeprefs-door.msh",   "scripts/noticeprefs-door.msh",
        "conf/units/noticehub.msh",          "conf/units/usersvc-noticehub.msh",
        "conf/units/noticehub-door.msh",     "scripts/noticehub-door.msh",
        "conf/units/hubcrash.msh",           "scripts/hubcrash.msh",
        "conf/sessiongui/hubcheck.msh",      "scripts/hubcheck.msh",
        "conf/units/hublink.msh",            "conf/units/usersvc-noticefab.msh",
        "conf/units/noticefab-door.msh",     "scripts/noticefab-door.msh",
        "conf/units/noticefab-svc.msh",      "scripts/noticefab-svc.msh",
        "conf/units/backupjob.msh",          "scripts/backupjob.msh",
        "conf/sessiongui/fabcheck.msh",      "scripts/fabcheck.msh",
        "conf/units/usersvc-noticetime.msh", "conf/units/noticetime-door.msh",
        "scripts/noticetime-door.msh",       "conf/sessiongui/timecheck.msh",
        "scripts/timecheck.msh",             "conf/sessiongui/timepost.msh",
        "scripts/timepost.msh",              "conf/units/rp1-clocks.msh",
        "conf/sessiongui/netcheck-a.msh",    "conf/sessiongui/netcheck-b.msh",
        "scripts/netcheck.msh",
        "conf/units/webslow.msh",            "scripts/webslow.msh",
        "conf/sessiongui/dlcheck.msh",       "scripts/dlcheck.msh",
        "web/utf8.txt",                      "web/bytes.bin",
        "conf/units/firmware.msh",           "conf/units/hvsprobe.msh",
        "conf/units/hvs.msh",                "conf/units/hvs565.msh",
        "conf/units/hvsiommu.msh",           "conf/units/hvsrefuse.msh",
        "conf/units/hvsown.msh",             "conf/units/hvspoll.msh",
        "conf/units/hvsfake-late.msh",       "conf/units/hvsfake-latelost.msh",
        "conf/units/hvsflip.msh",
        "conf/units/hvsfake-stand.msh",      "conf/units/hvsfake-standfail.msh",
        "conf/units/hvsfake.msh",            "conf/units/compositor-flip.msh",
        "conf/units/hvsfake-bare.msh",       "conf/units/hvsfake-novblank.msh",
        "conf/units/flip-drill.msh",         "scripts/flip-drill.msh",
        "conf/units/trial-script.msh",       "conf/units/trial-dummy.msh",
        "scripts/trial-drill.msh",
        "conf/units/blk-parts.msh",          "conf/units/part-make.msh",
        "conf/units/part-check.msh",         "conf/units/sd.msh",
        "conf/units/sd-parts.msh",           "conf/units/sd-part-make.msh",
        "conf/units/sd-part-check.msh",      "conf/units/sysvol.msh",
        "conf/sysvol.pass",                  "conf/units/nvme.msh",
        "conf/units/nvme-parts.msh",         "conf/units/nvme-part-make.msh",
        "conf/units/nvme-part-check.msh",    "conf/units/soc-reset.msh",
        "conf/units/pcie-ext.msh",           "conf/units/sysinstall.msh",
        "conf/units/install-script.msh",     "scripts/install.msh",
        "conf/units/sysupdate.msh",          "conf/units/update-script.msh",
        "scripts/update-drill.msh",          "conf/msh/update.msh",
        "conf/units/updkey-script.msh",      "scripts/updkey-drill.msh",
        "conf/units/soc-pins.msh",           "conf/units/usb.msh",
        "conf/units/usb-drill.msh",          "conf/units/usb1.msh",
        "conf/units/usb-keys.msh",           "conf/units/usb-mouse.msh",
        "conf/units/screen.msh",             "conf/units/screen-term.msh",
        "conf/units/usersvc-screen.msh",     "conf/units/gui-screen.msh",
        "conf/units/usbhid-drill.msh",       "conf/units/usbhid-drill-mouse.msh",
        "conf/units/usbhid-drill-keys.msh",  "conf/units/keysvc.msh",
        "conf/units/keysvc-usb.msh",
        "conf/units/gui-screen-down.msh",    "conf/units/first-login-down.msh",
    }) |f| {
        // A board's build ships no users: its first is made at the
        // login screen (conf/system-machine.msh says why).
        const from = if (board == .rpi5 and std.mem.eql(u8, f, "conf/system.msh")) "conf/system-machine.msh" else f;
        pack.addPrefixedFileArg(b.fmt("{s}=", .{f}), b.path(b.fmt("boot/{s}", .{from})));
        pack_guest.addPrefixedFileArg(b.fmt("{s}=", .{f}), b.path(b.fmt("boot/{s}", .{f})));
    }
    // The documentation: every page under docs/, as the archive's
    // docs/, which the filesystem serves read-only as boot/docs. `help`
    // reads them there, so a system's help is its own build's.
    for (docPages(b, "docs")) |f| {
        pack.addPrefixedFileArg(b.fmt("docs/{s}=", .{f}), b.path(b.fmt("docs/{s}", .{f})));
    }
    for (docPages(b, "docs/commands")) |f| {
        pack.addPrefixedFileArg(b.fmt("docs/commands/{s}=", .{f}), b.path(b.fmt("docs/commands/{s}", .{f})));
    }
    // bench's `script` group: the programs under bench/js/, as the
    // archive's bench/js/ (the filesystem's boot/bench/js/), each run in
    // a script domain of its own by bench (`bench script`).
    for (filesEnding(b, "bench/js", ".js")) |f| {
        pack.addPrefixedFileArg(b.fmt("bench/js/{s}=", .{f}), b.path(b.fmt("bench/js/{s}", .{f})));
    }
    // The Raspberry Pi 5's Wi-Fi firmware, when fetched
    // (tools/fetch-wifi-firmware.sh into firmware/cypress, ignored by
    // git) and the build is that board's: the chip is loaded from the
    // boot archive at every start. A build without it says so when the
    // chip is asked for.
    if (board == .rpi5) {
        if (std.Io.Dir.cwd().access(b.graph.io, "firmware/cypress/43455.bin", .{})) |_| {
            for ([_][]const u8{ "43455.bin", "43455.clm", "43455.txt" }) |f| {
                pack.addPrefixedFileArg(b.fmt("firmware/cypress/{s}=", .{f}), b.path(b.fmt("firmware/cypress/{s}", .{f})));
            }
        } else |_| {}
    }
    // The Acid3 test, when fetched (tools/fetch-acid3.sh into
    // tools/testdata/acid3, ignored by git): served by the web fixture
    // under web/acid3/ for the acid3 drill, which skips without it.
    if (std.Io.Dir.cwd().access(b.graph.io, "tools/testdata/acid3/test.html", .{})) |_| {
        for ([_][]const u8{ "test.html", "empty.css", "empty.html", "empty.png", "empty.xml", "support-a.png", "support-b.png", "svg.xml", "xhtml.1", "xhtml.2", "xhtml.3" }) |f| {
            pack.addPrefixedFileArg(b.fmt("web/acid3/{s}=", .{f}), b.path(b.fmt("tools/testdata/acid3/{s}", .{f})));
            pack_guest.addPrefixedFileArg(b.fmt("web/acid3/{s}=", .{f}), b.path(b.fmt("tools/testdata/acid3/{s}", .{f})));
        }
    } else |_| {}
    // The language's standard library: mshl modules under lib/msh/,
    // host-tested with the interpreter, served by the archive as lib/
    // and installed into the store at boot (`use math`).
    for ([_][]const u8{ "math.msh", "web.msh" }) |f| {
        pack.addPrefixedFileArg(b.fmt("lib/{s}=", .{f}), b.path(b.fmt("lib/msh/{s}", .{f})));
        pack_guest.addPrefixedFileArg(b.fmt("lib/{s}=", .{f}), b.path(b.fmt("lib/msh/{s}", .{f})));
    }
    // The server identity the drill's `serve` over TLS presents (a
    // certificate for tls.moss.test and its key), given to the unit as
    // capabilities — not assets.
    // `moss-web-server` is the web fixture server's identity (www.moss.test).
    for ([_][]const u8{ "moss-test-server.pem", "moss-test-server.key", "moss-web-server.pem", "moss-web-server.key" }) |f| {
        pack.addPrefixedFileArg(b.fmt("tls/{s}=", .{f}), b.path(b.fmt("lib/tls/{s}", .{f})));
        pack_guest.addPrefixedFileArg(b.fmt("tls/{s}=", .{f}), b.path(b.fmt("lib/tls/{s}", .{f})));
    }
    // The trust roots, as assets seeded into the filesystem at first boot
    // and updatable in place: `assets/tls/roots.pem` is what the system
    // trusts — the drills' own test root followed by the public bundle,
    // so the desktop's Web app reaches real sites over https (until
    // 2026-09-18 it held the test root alone, and every public site was
    // "Cannot open"). `ca-bundle.pem` is the Mozilla bundle as curl
    // publishes it — a realistic 190 KB asset, and the "other" root set
    // the drill swaps in to prove a hot update changes trust with no
    // restart; `other-ca.pem` is a second small root for the same.
    const roots_seed = b.addSystemCommand(&.{ "cat", "lib/tls/moss-test-ca.pem", "boot/tls/roots.pem" });
    roots_seed.addFileInput(b.path("lib/tls/moss-test-ca.pem"));
    roots_seed.addFileInput(b.path("boot/tls/roots.pem"));
    const roots_seed_path = roots_seed.captureStdOut(.{ .basename = "roots.pem" });
    pack.addPrefixedFileArg("assets/tls/roots.pem=", roots_seed_path);
    pack_guest.addPrefixedFileArg("assets/tls/roots.pem=", roots_seed_path);
    const asset_files = [_]struct { at: []const u8, from: []const u8 }{
        .{ .at = "assets/licenses/phosphor.txt", .from = "lib/ui/phosphor/LICENSE" },
        .{ .at = "assets/tls/ca-bundle.pem", .from = "boot/tls/roots.pem" },
        .{ .at = "assets/tls/other-ca.pem", .from = "lib/tls/other-ca.pem" },
        // The bundled system font families (OFL), seeded into the assets
        // tier where fontsvc reads them.
        .{ .at = "assets/fonts/IBMPlexSans.ttf", .from = "assets/fonts/IBMPlexSans.ttf" },
        .{ .at = "assets/fonts/IBMPlexMono-Regular.ttf", .from = "assets/fonts/IBMPlexMono-Regular.ttf" },
        // The web's fallback face (Apache-2.0): Han, kana and Hangul for
        // the text a page's own faces lack. Not a system family, so not
        // under fonts/ where fontsvc registers them; the web host packs it
        // for every page as the third face.
        .{ .at = "assets/fallback/DroidSansFallbackFull.ttf", .from = "assets/fonts/DroidSansFallbackFull.ttf" },
        // Serif (WOFF) and Source Code Pro (OpenType/CFF) ship uninstalled,
        // in a staging tier — fonts a user can install (copy into
        // assets/fonts and rescan), which the fontrescan drill exercises.
        // Between them they cover both container front-ends: WOFF (zlib) and
        // OTF (`CFF ` Type2 charstrings, cubic outlines).
        .{ .at = "assets/available/IBMPlexSerif.woff", .from = "assets/fonts/IBMPlexSerif.woff" },
        .{ .at = "assets/available/SourceCodePro.otf", .from = "assets/fonts/SourceCodePro-Regular.otf" },
        // The WOFF2 installable (Brotli + glyf transform) — a real, small
        // TrueType-flavoured WOFF2. Its own family name (Source Code Pro
        // ExtraLight) keeps it distinct from the OTF above, so both register.
        .{ .at = "assets/available/SourceCodeProExtraLight.woff2", .from = "lib/woff2/scp.woff2" },
        // The CLDR locale database (tools/cldrgen from third_party/cldr),
        // seeded where the locale service reads it and swaps it live.
        .{ .at = "assets/locale/cldr.db", .from = "assets/locale/cldr.db" },
        // The time zone database (tools/tz-project.py from the IANA
        // database of the machine it was run on), beside it.
        .{ .at = "assets/locale/tz.db", .from = "assets/locale/tz.db" },
        // The keyboard layouts and Compose table (tools/kbdgen from
        // third_party/xkeyboard-config, xorgproto and libX11, whose
        // notices go beside it): keysvc's, from the
        // archive (it is needed before any volume is open: the
        // passphrase is typed on it).
        .{ .at = "assets/keyboard/layouts.db", .from = "assets/keyboard/layouts.db" },
        .{ .at = "assets/licenses/xkeyboard-config.txt", .from = "third_party/xkeyboard-config/COPYING" },
        .{ .at = "assets/licenses/xorgproto.txt", .from = "third_party/xorgproto/COPYING-x11proto" },
        .{ .at = "assets/licenses/libX11.txt", .from = "third_party/libX11/COPYING" },
    };
    for (asset_files) |a| {
        pack.addPrefixedFileArg(b.fmt("{s}=", .{a.at}), b.path(a.from));
        pack_guest.addPrefixedFileArg(b.fmt("{s}=", .{a.at}), b.path(a.from));
    }
    // The scripts' faces (OFL; assets/fonts/README): one file per script
    // the system faces lack, under scripts/ where neither fontsvc's
    // family registry nor the web host's pack looks. Each is read on the
    // first use of its script: fontsvc maps it from the archive, a web
    // host reads it from its view for the pages that ask. The host's
    // archive only: the guest kernel's archive rides inside the host's
    // (img/moss-guest), so 6.3 MB there would be 12.7 in every image, and
    // a guest node's text in these scripts is boxes (its web host says
    // it has no view of them).
    inline for (@typeInfo(script_lib.Face).@"enum".fields) |fld| {
        const face: script_lib.Face = @enumFromInt(fld.value);
        if (face != .han) {
            pack.addPrefixedFileArg(b.fmt("assets/{s}=", .{face.path()}), b.path(b.fmt("assets/fonts/{s}", .{face.file()})));
        }
    }
    // The named families' faces (Apache-2.0 and OFL; assets/fonts/README):
    // Arimo, Tinos, Cousine, Carlito and Caladea, four styles each, the
    // metric-compatible stand-ins for the desktop families pages name
    // (lib/web/families.zig). Under families/, where neither fontsvc's
    // registry nor the scripts' view looks: a web host reads one for its
    // pages the first time a page's style names it. The host's archive
    // only, as the scripts' faces.
    for (0..families_lib.Face.count) |i| {
        var nb: [32]u8 = undefined;
        const file = families_lib.Face.at(i).?.file(&nb);
        pack.addPrefixedFileArg(b.fmt("assets/{s}/{s}=", .{ families_lib.dir, file }), b.path(b.fmt("assets/fonts/{s}", .{file})));
    }

    const user_blobs = b.addWriteFiles();
    // The programs build for either port (user/usys.zig is the runtime's
    // seam); the guest and the guest kernel are the aarch64 hypervisor's.
    for (user_progs) |p| {
        const prog_mod = b.createModule(.{
            .root_source_file = b.path(p.src),
            .target = user_target,
            .optimize = user_optimize,
            .code_model = .small,
        });
        prog_mod.addImport("shared", shared_mod);
        prog_mod.addImport("mosslib", lib_mod);
        // The page domain's check of its restyles and kept layouts against
        // ones made from scratch (`-Dweb-check`): slow, for a drill run.
        if (std.mem.eql(u8, p.name, "webpage")) {
            const wopts = b.addOptions();
            wopts.addOption(bool, "check", b.option(bool, "web-check", "The page domain checks every incremental restyle and kept layout against one from scratch (slow; for a drill)") orelse false);
            prog_mod.addOptions("webopts", wopts);
        }
        // The time service is told when its source was committed: no
        // server's answer earlier than that is believed. The commit's
        // date and not the build's, so the same source builds the same
        // image; 0 (no floor) outside a git checkout.
        if (std.mem.eql(u8, p.name, "clock")) {
            var code: u8 = 0;
            const out = b.runAllowFail(&.{ "git", "log", "-1", "--format=%ct" }, &code, .ignore) catch "0";
            const info = b.addOptions();
            info.addOption(u64, "source_epoch_s", std.fmt.parseInt(u64, std.mem.trim(u8, out, " \r\n"), 10) catch 0);
            prog_mod.addOptions("build_info", info);
        }
        const prog = b.addExecutable(.{
            .name = b.fmt("{s}.elf", .{p.name}),
            .root_module = prog_mod,
        });
        prog.setLinkerScript(b.path("user/user.ld"));
        prog.entry = .{ .symbol_name = "_ustart" };
        const prog_bin = b.addObjCopy(prog.getEmittedBin(), .{
            .format = .bin,
            .basename = b.fmt("{s}.bin", .{p.name}),
        });
        pack.addPrefixedFileArg(b.fmt("img/{s}=", .{p.name}), prog_bin.getOutput());
        pack_guest.addPrefixedFileArg(b.fmt("img/{s}=", .{p.name}), prog_bin.getOutput());
    }
    // A guest: bare-metal code the VMM loads into a VM's RAM. Raw binary,
    // linked at the guest's RAM base, no MOSS header; one per port.
    {
        const guest_mod = b.createModule(.{
            .root_source_file = b.path(if (arch == .x86_64) "guest/hello_x86.zig" else "guest/hello.zig"),
            .target = user_target,
            .optimize = .ReleaseSmall,
            .code_model = .small,
            .red_zone = if (arch == .x86_64) false else null,
        });
        const guest = b.addExecutable(.{ .name = "guest-hello.elf", .root_module = guest_mod });
        guest.setLinkerScript(b.path(if (arch == .x86_64) "guest/guest_x86.ld" else "guest/guest.ld"));
        guest.entry = .{ .symbol_name = "_start" };
        const guest_bin = b.addObjCopy(guest.getEmittedBin(), .{ .format = .bin, .basename = "guest-hello.bin" });
        pack.addPrefixedFileArg("img/guest-hello=", guest_bin.getOutput());
        pack_guest.addPrefixedFileArg("img/guest-hello=", guest_bin.getOutput());
    }
    // The guest kernel: this very kernel, built to boot the guest profile
    // and report, embedding the guest archive; the host archive carries
    // it as img/moss-guest for the VMM to load — the raw Image on
    // aarch64, the ELF (debug info stripped) on x86_64.
    {
        const guest_blobs = b.addWriteFiles();
        _ = guest_blobs.addCopyFile(marc_guest_out, "bootfs.marc");
        const guest_blobs_src = guest_blobs.add("user_blobs.zig", "pub const bootfs = @embedFile(\"bootfs.marc\");\n");
        const gopts = b.addOptions();
        for ([_][]const u8{
            "panic_test",     "fault_test",      "sched_test",     "domain_test",
            "ipc_test",       "init_test",       "sandbox_test",   "flap_test",
            "blk_test",       "gpu_test",        "term_test",      "input_test",
            "seat_test",      "gseat_test",      "comp_test",      "focus_test",
            "trust_test",     "readers_test",    "gui_test",       "guilogin_test",
            "gtrust_test",    "gsession_test",   "lconsole_test",  "gisession_test",
            "fs_test",        "net_test",        "fabric_test",    "shell_test",
            "serial_test",    "rng_test",        "smmu_test",      "vm_test",
            "guest_test",     "vmnode_test",     "pan_test",       "cpu_test",
            "users_test",     "login_test",      "flogin_test",    "dot_test",
            "gboom_test",     "fontrescan_test", "ptr_test",       "pointer_test",
            "guiclick_test",  "fontscale_test",  "guishell_test",  "guishellro_test",
            "display_test",   "largetext_test",  "power_test",     "restart_test",
            "fabgui_test",    "fabsignal_test",  "locale_test",    "localeupd_test",
            "desktop_test",   "topbar_test",     "dock_test",      "listdemo_test",
            "explorer_test",  "browse_test",     "netbrowse_test", "cascade_test",
            "terminal_test",  "editor_test",     "activity_test",  "netconf_test",
            "console_test",   "nodes_test",      "nodevm_test",    "web_test",
            "webpage_test",   "browser_test",    "jsrun_test",     "acid3_test",
            "webfab_test",    "webexit_test",    "sysvol_test",    "install_test",
            "update_test",    "updkey_test",     "usb_test",       "usbhid_test",
            "firstboot_test", "passform_test",   "help_test",      "updgui_test",
            "keptring_test",  "notices_test",    "dnsfilter_test",
            "sitecheck_test", "bench_test",
        }) |on| gopts.addOption(bool, on, false);
        gopts.addOption(bool, "guest_kernel", true);
        const gmod = b.createModule(.{
            .root_source_file = b.path("kernel/main.zig"),
            .target = kernel_target,
            .optimize = optimize,
            .code_model = kernel_code_model,
            .red_zone = kernel_red_zone,
            // x86_64 embeds the ELF: without debug info, or the archive
            // would carry the DWARF of a whole kernel.
            .strip = if (arch == .x86_64) true else null,
        });
        gmod.addImport("shared", shared_mod);
        gmod.addOptions("build_options", gopts);
        gmod.addAnonymousImport("user_blobs", .{ .root_source_file = guest_blobs_src });
        const gkernel = b.addExecutable(.{ .name = "moss-guest.elf", .root_module = gmod, .use_llvm = if (arch == .x86_64) true else null });
        gkernel.setLinkerScript(linker_script);
        if (arch == .x86_64) {
            pack.addPrefixedFileArg("img/moss-guest=", gkernel.getEmittedBin());
        } else {
            const gkernel_bin = b.addObjCopy(gkernel.getEmittedBin(), .{ .format = .bin, .basename = "moss-guest.bin" });
            pack.addPrefixedFileArg("img/moss-guest=", gkernel_bin.getOutput());
        }
    }

    _ = user_blobs.addCopyFile(marc_out, "bootfs.marc");
    const user_blobs_src = user_blobs.add(
        "user_blobs.zig",
        "pub const bootfs = @embedFile(\"bootfs.marc\");\n",
    );
    kernel_mod.addAnonymousImport("user_blobs", .{
        .root_source_file = user_blobs_src,
    });
    // The `+1x` rows' archive: this one with the home skeleton at 1.0×
    // (boot/conf/skel/font-1x.msh), so a fresh home's saved text scale
    // is the system size, as on a machine whose user set it in Settings.
    const pack_1x = b.addRunArtifact(mkmarc);
    const marc_1x_out = pack_1x.addOutputFileArg("bootfs.marc");
    pack_1x.addArg("--base");
    pack_1x.addFileArg(marc_out);
    pack_1x.addPrefixedFileArg("conf/skel/font.msh=", b.path("boot/conf/skel/font-1x.msh"));
    const user_blobs_1x = b.addWriteFiles();
    _ = user_blobs_1x.addCopyFile(marc_1x_out, "bootfs.marc");
    const user_blobs_1x_src = user_blobs_1x.add(
        "user_blobs.zig",
        "pub const bootfs = @embedFile(\"bootfs.marc\");\n",
    );

    const kernel = b.addExecutable(.{
        .name = "moss-kernel.elf",
        .root_module = kernel_mod,
        // The self-hosted x86_64 backend assumes SSE; the kernel is built
        // without it, by LLVM.
        .use_llvm = if (arch == .x86_64) true else null,
    });
    kernel.setLinkerScript(board_script);
    b.installArtifact(kernel);

    // The Raspberry Pi 5's boot partition, as a directory: the kernel
    // under the name its bootloader looks for, the board's devicetree
    // (tools/fetch-rpi5-dtb.sh), and the two text files the bootloader
    // reads. Copy its contents onto a FAT partition (SD card, or served
    // over TFTP for a network boot).
    if (board == .rpi5) {
        const pi_dir: std.Build.InstallDir = .{ .custom = "rpi5-boot" };
        const pi_bin = b.addObjCopy(kernel.getEmittedBin(), .{ .format = .bin, .basename = "kernel8.img" });
        const pi_files = b.addWriteFiles();
        const pi_step = b.step("rpi5-boot", "Assemble the Raspberry Pi 5 boot partition in zig-out/rpi5-boot (needs -Dboard=rpi5 and tools/fetch-rpi5-dtb.sh run once)");
        pi_step.dependOn(&b.addInstallFileWithDir(pi_bin.getOutput(), pi_dir, "kernel8.img").step);
        pi_step.dependOn(&b.addInstallFileWithDir(b.path("tools/testdata/rpi5/bcm2712-rpi-5-b.dtb"), pi_dir, "bcm2712-rpi-5-b.dtb").step);
        // os_check=0: the bootloader otherwise refuses a kernel that is
        // not a Linux it recognises. uart_2ndstage: its own progress on
        // the UART, so a silent kernel can be told from a failed load.
        // pciex4_reset=0: do not reset the PCIe link to RP1 before
        // starting the kernel — the bootloader has brought it up and
        // loaded RP1's firmware, and moss has no driver to do it again.
        pi_step.dependOn(&b.addInstallFileWithDir(pi_files.add("config.txt",
            \\# moss on a Raspberry Pi 5 (written by `zig build -Dboard=rpi5 rpi5-boot`).
            \\kernel=kernel8.img
            \\arm_64bit=1
            \\os_check=0
            \\enable_uart=1
            \\uart_2ndstage=1
            \\pciex4_reset=0
            \\
        ), pi_dir, "config.txt").step);
        // The kernel's boot arguments: the bootloader puts this line in
        // the devicetree's /chosen/bootargs. The serial profile: msh on
        // the debug UART, the filesystem on a memory disk; `interactive`
        // starts it with no drill around it.
        pi_step.dependOn(&b.addInstallFileWithDir(pi_files.add("cmdline.txt", "profile=serial interactive\n"), pi_dir, "cmdline.txt").step);
    }

    // QEMU virt only provides a DTB for Linux-boot-protocol payloads, so the
    // bootable artifact is the raw arm64 Image; the ELF is kept for symbols.
    const kernel_bin = b.addObjCopy(kernel.getEmittedBin(), .{
        .format = .bin,
        .basename = "moss-kernel.bin",
    });
    const install_bin = b.addInstallBinFile(kernel_bin.getOutput(), "moss-kernel.bin");
    b.getInstallStep().dependOn(&install_bin.step);

    // Every boot carries a virtio-rng: the entropy driver is part of the
    // base system (fabric handshakes refuse to run without it). Devices
    // are modern-only virtio over PCI (the SMMU sits in front of PCIe;
    // `-nic none` suppresses QEMU's stray default NIC).
    const qemu_common = [_][]const u8{
        "-smp",                                               "4",
        "-m",                                                 "512M",
        "-nographic",                                         "-nic",
        "none",                                               "-device",
        "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
    };

    // The x86_64 boot's firmware and loader, from the host's share
    // directory unless told otherwise.
    const share = if (builtin.os.tag == .macos) "/opt/homebrew/share" else "/usr/share";
    const limine_dir = b.option([]const u8, "limine", "directory holding Limine's BOOTX64.EFI") orelse b.fmt("{s}/limine", .{share});
    const ovmf_code = b.option([]const u8, "ovmf", "the x86_64 OVMF code flash image") orelse b.fmt("{s}/qemu/edk2-x86_64-code.fd", .{share});
    const ovmf_vars = b.option([]const u8, "ovmf-vars", "the OVMF variable store template") orelse b.fmt("{s}/qemu/edk2-i386-vars.fd", .{share});
    const run_step = b.step("run", "Boot the kernel in QEMU (aarch64: TCG; x86_64: OVMF + Limine, KVM when there). Ctrl-A X exits.");
    if (arch == .aarch64) {
        const run_qemu = b.addSystemCommand(&.{
            "qemu-system-aarch64",
            "-machine",
            "virt,gic-version=3,iommu=smmuv3,virtualization=on",
            "-cpu",
            "cortex-a76",
        });
        run_qemu.addArgs(&qemu_common);
        run_qemu.addArg("-kernel");
        run_qemu.addFileArg(kernel_bin.getOutput());
        run_step.dependOn(&run_qemu.step);
    } else {
        // UEFI boot: OVMF from the host's QEMU (the code flash read-only,
        // a scratch copy of the variable store), Limine's BOOTX64.EFI
        // beside the kernel ELF and a limine.conf in a directory QEMU
        // exposes as a FAT volume on virtio-blk. No disk image tooling.
        const esp = b.addWriteFiles();
        _ = esp.addCopyFile(kernel.getEmittedBin(), "moss-kernel.elf");
        _ = esp.addCopyFile(.{ .cwd_relative = b.fmt("{s}/BOOTX64.EFI", .{limine_dir}) }, "EFI/BOOT/BOOTX64.EFI");
        _ = esp.add("limine.conf", "timeout: 0\nserial: yes\n\n/moss\n    protocol: limine\n    path: boot():/moss-kernel.elf\n    cmdline: profile=system\n");
        const vars = b.addWriteFiles();
        const vars_fd = vars.addCopyFile(.{ .cwd_relative = ovmf_vars }, "vars.fd");
        const run_x86 = b.addSystemCommand(&.{ "qemu-system-x86_64", "-machine", "q35" });
        if (!force_tcg) run_x86.addArgs(&.{ "-accel", "kvm" });
        run_x86.addArgs(&.{ "-accel", "tcg", "-cpu", "max" });
        run_x86.addArgs(&.{ "-device", "intel-iommu,scalable-mode=on,fsts=on" });
        run_x86.addArgs(&qemu_common);
        run_x86.addArgs(&.{ "-drive", b.fmt("if=pflash,format=raw,readonly=on,file={s}", .{ovmf_code}) });
        run_x86.addArg("-drive");
        run_x86.addPrefixedFileArg("if=pflash,format=raw,file=", vars_fd);
        run_x86.addArg("-drive");
        run_x86.addPrefixedDirectoryArg("format=raw,readonly=on,if=virtio,file=fat:ro:", esp.getDirectory());
        run_step.dependOn(&run_x86.step);
    }

    const run_hvf = b.addSystemCommand(&.{
        "qemu-system-aarch64",
        "-machine",
        "virt,gic-version=3,iommu=smmuv3,accel=hvf",
        "-cpu",
        "host",
    });
    run_hvf.addArgs(&qemu_common);
    run_hvf.addArg("-kernel");
    run_hvf.addFileArg(kernel_bin.getOutput());
    const run_hvf_step = b.step("run-hvf", "Boot the kernel in QEMU with Hypervisor.framework acceleration.");
    run_hvf_step.dependOn(&run_hvf.step);

    // run-blk: like run, plus a scratch virtio disk (created if missing).
    const mkdisk = b.addSystemCommand(&.{
        "sh", "-c", "test -f zig-out/disk.img || dd if=/dev/zero of=zig-out/disk.img bs=1048576 count=4 2>/dev/null",
    });
    const run_blk = b.addSystemCommand(&.{
        "qemu-system-aarch64",
        "-machine",
        "virt,gic-version=3,iommu=smmuv3,virtualization=on",
        "-cpu",
        "cortex-a76",
        "-drive",
        "if=none,file=zig-out/disk.img,format=raw,id=hd",
        "-device",
        "virtio-blk-pci,disable-legacy=on,iommu_platform=on,drive=hd",
    });
    run_blk.addArgs(&qemu_common);
    run_blk.addArg("-kernel");
    run_blk.addFileArg(kernel_bin.getOutput());
    run_blk.step.dependOn(&mkdisk.step);
    const run_blk_step = b.step("run-blk", "Boot with a virtio disk attached (pairs with -Dblk-test).");
    run_blk_step.dependOn(&run_blk.step);

    // run-gui: boot a GUI profile in a window and drive it by hand. No
    // drill harness — the `interactive` cmdline key makes the kernel spawn
    // root for the profile and wait (no deadline, no leak check), so the
    // *installed* kernel serves it (this step depends on the install).
    // The graphical devices (a GPU to render on, a keyboard to type into)
    // plus a scratch disk so the disk-backed profiles (gsession,
    // gisession, gboom) get their mossfs view (idle for the others). The
    // display is VNC, not `-display cocoa`: cocoa mangles a small 640x480
    // guest on a Retina Mac (it showed the scanout clipped into a corner),
    // while VNC serves the framebuffer 1:1. The step backgrounds QEMU,
    // opens the macOS VNC viewer at it, and waits; the app's exit (or
    // Ctrl-C) ends it. Kernel log: zig-out/gui-run-kernel.log.
    if (arch == .aarch64) {
        // The host window is the monitor: its size is what virtio-gpu's EDID
        // reports as native, so this is the resolution the desktop boots at.
        const gpu_dev = "virtio-gpu-pci,disable-legacy=on,iommu_platform=on,xres=1920,yres=1200";
        // The display is QEMU's native cocoa window (Retina-aware in
        // QEMU 11), shown 1:1 at the 1280x1024 scanout — `zoom-to-fit=off`
        // keeps it crisp rather than stretched. QEMU runs in the
        // foreground and owns the window; closing the window or quitting
        // the app (or Ctrl-C here) ends it. Kernel log:
        // zig-out/gui-run-kernel.log. (VNC was the workaround when the
        // scanout was a tiny 640x480 that cocoa clipped into a corner.)
        // Three NICs and two entropy devices. The first NIC is the cluster
        // segment (a hub, so the guishell profile's fabric address
        // 10.77.0.1 is real); the second is on the same hub and is a guest
        // node's — the Nodes app starts a moss kernel in a VM with it and
        // the second rng passed through, and the guest joins the fabric
        // as node 2; the third is QEMU's user network, leased by DHCP
        // (10.0.2.15, outbound through the host). Settings persists what
        // it applies, on the disk.
        const script = b.fmt(
            \\set -e
            \\test -f zig-out/gui-disk.img || dd if=/dev/zero of=zig-out/gui-disk.img bs=1048576 count=64 2>/dev/null
            \\echo ">> moss GUI ({s}) in a native window; drive with Tab/Enter/typing/mouse."
            \\echo ">> quit the app, close the window, or press Ctrl-C here to stop."
            \\exec qemu-system-aarch64 -machine virt,gic-version=3,iommu=smmuv3,{s} -cpu {s} \
            \\  -smp 4 -m 512M -nic none \
            \\  -device virtio-rng-pci,disable-legacy=on,iommu_platform=on \
            \\  -netdev hubport,id=h1,hubid=0 \
            \\  -device virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1 \
            \\  -netdev hubport,id=h2,hubid=0 \
            \\  -device virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h2 \
            \\  -netdev user,id=n2 \
            \\  -device virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n2 \
            \\  -device virtio-rng-pci,disable-legacy=on,iommu_platform=on \
            \\  -device {s} \
            \\  -device virtio-keyboard-pci,disable-legacy=on,iommu_platform=on \
            \\  -device virtio-tablet-pci,disable-legacy=on,iommu_platform=on \
            \\  -drive if=none,file=zig-out/gui-disk.img,format=raw,id=hd \
            \\  -device virtio-blk-pci,disable-legacy=on,iommu_platform=on,drive=hd \
            \\  -display cocoa,zoom-to-fit=off,show-cursor=on \
            \\  -serial file:zig-out/gui-run-kernel.log \
            \\  -append "profile={s} interactive" \
            \\  -kernel zig-out/bin/moss-kernel.bin
        , .{ gui_profile, if (force_hvf) "accel=hvf,kernel-irqchip=off,its=on" else "virtualization=on", if (force_hvf) "host" else "cortex-a76", gpu_dev, gui_profile });
        const run_gui = b.addSystemCommand(&.{ "sh", "-c", script });
        run_gui.step.dependOn(b.getInstallStep());
        const run_gui_step = b.step("run-gui", "Boot a GUI profile in a native cocoa window and drive it by hand (-Dgui-profile=gui|guilogin|gtrust|gsession|gisession|gboom|guishell|editor; kernel log: zig-out/gui-run-kernel.log).");
        run_gui_step.dependOn(&run_gui.step);
    }

    // run-shell: the interactive developer boot. YOUR TERMINAL IS MSH —
    // the virtio console rides stdio while the kernel log goes to a file.
    // Build with -Dshell-test (the same topology the scripted check uses).
    const mkdisk_sh = b.addSystemCommand(&.{
        "sh", "-c", "test -f zig-out/shell-disk.img || dd if=/dev/zero of=zig-out/shell-disk.img bs=1048576 count=8 2>/dev/null",
    });
    const run_shell = b.addSystemCommand(&.{
        "qemu-system-aarch64",
        "-machine",
        "virt,gic-version=3,iommu=smmuv3,virtualization=on",
        "-cpu",
        "cortex-a76",
        "-drive",
        "if=none,file=zig-out/shell-disk.img,format=raw,id=hd",
        "-device",
        "virtio-blk-pci,disable-legacy=on,iommu_platform=on,drive=hd",
        "-nic",
        "none",
        "-device",
        "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
        "-device",
        "virtio-serial-pci,disable-legacy=on,iommu_platform=on",
        "-chardev",
        "stdio,id=c0,signal=off",
        "-device",
        "virtconsole,chardev=c0",
        "-netdev",
        "user,id=un0",
        "-device",
        "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=un0",
        "-display",
        "none",
        "-serial",
        "file:zig-out/shell-kernel.log",
        "-smp",
        "4",
        "-m",
        "512M",
    });
    run_shell.step.dependOn(&mkdisk_sh.step);
    const run_shell_step = b.step("run-shell", "Interactive msh console on your terminal (kernel log: zig-out/shell-kernel.log; exit with the `exit` command).");
    run_shell_step.dependOn(&run_shell.step);

    // run-login: the multi-user boot. Seat 0 is your terminal, seat 1 a
    // TCP console (`nc 127.0.0.1 31905`); log in as alice / alice-pass or
    // bob / bob-pass (the drill's records, written at boot).
    const run_login = b.addSystemCommand(&.{
        "qemu-system-aarch64",
        "-machine",
        "virt,gic-version=3,iommu=smmuv3,virtualization=on",
        "-cpu",
        "cortex-a76",
        "-drive",
        "if=none,file=zig-out/shell-disk.img,format=raw,id=hd",
        "-device",
        "virtio-blk-pci,disable-legacy=on,iommu_platform=on,drive=hd",
        "-nic",
        "none",
        "-device",
        "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
        "-device",
        "virtio-serial-pci,disable-legacy=on,iommu_platform=on",
        "-chardev",
        "stdio,id=c0,signal=off",
        "-device",
        "virtconsole,chardev=c0",
        "-device",
        "virtio-serial-pci,disable-legacy=on,iommu_platform=on",
        "-chardev",
        "socket,id=c1,host=127.0.0.1,port=31905,server=on,wait=off",
        "-device",
        "virtconsole,chardev=c1",
        "-display",
        "none",
        "-serial",
        "file:zig-out/login-kernel.log",
        "-smp",
        "4",
        "-m",
        "512M",
        "-append",
        "profile=login",
    });
    run_login.step.dependOn(&mkdisk_sh.step);
    const run_login_step = b.step("run-login", "Multi-user boot: a login prompt on your terminal and on a TCP console at 127.0.0.1:31905 (kernel log: zig-out/login-kernel.log).");
    run_login_step.dependOn(&run_login.step);

    // run-net: virtio-net over slirp (v4 + v6), with a guestfwd echo server
    // (cat) at 10.0.2.100:9000.
    const run_net = b.addSystemCommand(&.{
        "qemu-system-aarch64",
        "-machine",
        "virt,gic-version=3,iommu=smmuv3,virtualization=on",
        "-cpu",
        "cortex-a76",
        "-netdev",
        "user,id=n0,guestfwd=tcp:10.0.2.100:9000-cmd:cat",
        "-device",
        "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
    });
    run_net.addArgs(&qemu_common);
    run_net.addArg("-kernel");
    run_net.addFileArg(kernel_bin.getOutput());
    const run_net_step = b.step("run-net", "Boot with a virtio NIC on slirp (pairs with -Dnet-test).");
    run_net_step.dependOn(&run_net.step);

    // run-cluster: two nodes on a private Ethernet segment (socket netdev),
    // node ids via bootargs. Node 2 powers off mid-run (the kill drill);
    // node 1 reports the verdict and powers off too.
    const cluster = b.addSystemCommand(&.{ "sh", "-c" });
    cluster.addArg(b.fmt(
        \\set -e
        \\K={s}
        \\qemu-system-aarch64 -machine virt,gic-version=3,iommu=smmuv3,virtualization=on -cpu cortex-a76 -smp 4 -m 512M -display none \
        \\  -nic none -device virtio-rng-pci,disable-legacy=on,iommu_platform=on \
        \\  -netdev socket,id=n0,listen=127.0.0.1:31337 -device virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0 \
        \\  -append "node=1" -serial file:zig-out/cluster-node1.log -kernel "$K" &
        \\A=$!
        \\sleep 1
        \\qemu-system-aarch64 -machine virt,gic-version=3,iommu=smmuv3,virtualization=on -cpu cortex-a76 -smp 4 -m 512M -display none \
        \\  -nic none -device virtio-rng-pci,disable-legacy=on,iommu_platform=on \
        \\  -netdev socket,id=n0,connect=127.0.0.1:31337 -device virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0 \
        \\  -append "node=2" -serial file:zig-out/cluster-node2.log -kernel "$K" &
        \\B=$!
        \\wait $A $B || true
        \\echo "=== node 1 ==="; cat zig-out/cluster-node1.log
        \\echo "=== node 2 ==="; cat zig-out/cluster-node2.log
    , .{"zig-out/bin/moss-kernel.bin"}));
    cluster.step.dependOn(b.getInstallStep());
    const cluster_step = b.step("run-cluster", "Boot a 2-node cluster (pairs with -Dfabric-test).");
    cluster_step.dependOn(&cluster.step);

    const shared_test_mod = b.createModule(.{
        .root_source_file = b.path("shared/lib.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    const keymap_test_mod = b.createModule(.{
        .root_source_file = b.path("lib/keymap.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    shared_test_mod.addImport("keymap", keymap_test_mod);
    const shared_tests = b.addTest(.{ .root_module = shared_test_mod });
    const keymap_tests = b.addTest(.{ .root_module = keymap_test_mod });
    const keymap_db_test_mod = b.createModule(.{
        .root_source_file = b.path("lib/keymap_db_test.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    keymap_db_test_mod.addAnonymousImport("layouts_db", .{ .root_source_file = b.path("assets/keyboard/layouts.db") });
    keymap_db_test_mod.addAnonymousImport("keyboard_golden", .{ .root_source_file = b.path("lib/testdata/keyboard-golden.txt") });
    const keymap_db_tests = b.addTest(.{ .root_module = keymap_db_test_mod });
    const dt_test_mod = b.createModule(.{
        .root_source_file = b.path("lib/dt.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    // The Pi 5's vendor tree, for the test of what its IOMMUs front,
    // when fetched (tools/fetch-rpi5-dtb.sh; ignored by git): without
    // it the test is given nothing and skips.
    if (std.Io.Dir.cwd().access(b.graph.io, "tools/testdata/rpi5/bcm2712-rpi-5-b.dtb", .{})) |_| {
        dt_test_mod.addAnonymousImport("rpi5_dtb", .{ .root_source_file = b.path("tools/testdata/rpi5/bcm2712-rpi-5-b.dtb") });
    } else |_| {
        dt_test_mod.addAnonymousImport("rpi5_dtb", .{ .root_source_file = b.addWriteFiles().add("no-rpi5.dtb", "") });
    }
    const dt_tests = b.addTest(.{ .root_module = dt_test_mod });
    const fbcon_test_mod = b.createModule(.{
        .root_source_file = b.path("kernel/fbcon.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    fbcon_test_mod.addImport("shared", shared_test_mod);
    const fbcon_tests = b.addTest(.{ .root_module = fbcon_test_mod });
    // The Pi 5 IOMMU's refusal runs (pure; bcmiommu.poll says them).
    const refusalrun_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("kernel/arch/aarch64/refusalrun.zig"),
        .target = host_target,
        .optimize = optimize,
    }) });
    // The Pi 5 IOMMUs' grant bookkeeping (pure; bcmiommu keeps the table).
    const bcmgrants_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("kernel/arch/aarch64/bcmgrants.zig"),
        .target = host_target,
        .optimize = optimize,
    }) });
    // Host baseline benchmarks (`zig build bench`): primitives + the
    // mossfs core over a RAM device, ReleaseFast. `bench-soft` strips the
    // CPU's AES feature to approximate today's no-NEON moss userspace.
    for ([_]struct { step: []const u8, soft: bool }{
        .{ .step = "bench", .soft = false },
        .{ .step = "bench-soft", .soft = true },
    }) |bv| {
        const btarget = if (bv.soft) b.resolveTargetQuery(.{
            .cpu_features_sub = std.Target.aarch64.featureSet(&.{.aes}),
        }) else b.resolveTargetQuery(.{});
        const blib = b.createModule(.{
            .root_source_file = b.path("lib/lib.zig"),
            .target = btarget,
            .optimize = .ReleaseFast,
        });
        const bfs = b.createModule(.{
            .root_source_file = b.path("user/mossfs.zig"),
            .target = btarget,
            .optimize = .ReleaseFast,
        });
        bfs.addImport("mosslib", blib);
        const bmod = b.createModule(.{
            .root_source_file = b.path("tools/bench.zig"),
            .target = btarget,
            .optimize = .ReleaseFast,
        });
        bmod.addImport("mosslib", blib);
        bmod.addImport("mossfs", bfs);
        const bexe = b.addExecutable(.{ .name = b.fmt("moss-{s}", .{bv.step}), .root_module = bmod });
        const brun = b.addRunArtifact(bexe);
        b.step(bv.step, if (bv.soft)
            "Host baselines with software AES (the pre-FP/SIMD reference point)"
        else
            "Host baselines (native AES)").dependOn(&brun.step);
    }

    // bench-host: moss's `bench` machine and pixels groups on the host
    // (lib/perfloops.zig), in the lines the board prints; benchcmp: two
    // result files (or serial logs) compared case by case.
    {
        const plib = b.createModule(.{ .root_source_file = b.path("lib/lib.zig"), .target = host_target, .optimize = .ReleaseSafe });
        const pmod = b.createModule(.{ .root_source_file = b.path("tools/benchhost.zig"), .target = host_target, .optimize = .ReleaseSafe });
        pmod.addImport("mosslib", plib);
        const pexe = b.addExecutable(.{ .name = "benchhost", .root_module = pmod });
        b.step("bench-host", "Run bench's machine and pixels groups on the host, in the board's format").dependOn(&b.addRunArtifact(pexe).step);
        const crun = b.addRunArtifact(pexe);
        crun.addArg("compare");
        if (b.args) |args| crun.addArgs(args);
        b.step("benchcmp", "Compare two bench result files: zig build benchcmp -- A B").dependOn(&crun.step);
    }

    // webshot: render a real URL on the host with the page's pipeline
    // into a PPM (`zig build webshot -- URL OUT.ppm [W] [H] [ZOOM%]`);
    // resources cached under zig-out/webshot-cache.
    {
        const wlib = b.createModule(.{ .root_source_file = b.path("lib/lib.zig"), .target = host_target, .optimize = .ReleaseSafe, .omit_frame_pointer = host_fp });
        const wmod = b.createModule(.{ .root_source_file = b.path("tools/webshot.zig"), .target = host_target, .optimize = .ReleaseSafe, .link_libc = true, .omit_frame_pointer = host_fp });
        wmod.addImport("mosslib", wlib);
        const wexe = b.addExecutable(.{ .name = "webshot", .root_module = wmod });
        const wrun = b.addRunArtifact(wexe);
        if (b.args) |args| wrun.addArgs(args);
        b.step("webshot", "Render a URL on the host with moss's web engine into a PPM").dependOn(&wrun.step);
        // `zig build webshot-bin`: the tool installed (zig-out/bin), for
        // runs of it side by side without the build's lock.
        b.step("webshot-bin", "Install the webshot tool into zig-out/bin").dependOn(&b.addInstallArtifact(wexe, .{}).step);
        // perf: the standing performance fixture for style and layout
        // (tools/testdata/web/perf/heavy.html) loaded with its scripts at
        // 1920x902 and its scenarios timed (`WEBSHOT_PERF`); offline.
        const prun = b.addRunArtifact(wexe);
        prun.setEnvironmentVariable("WEBSHOT_SCRIPTS", "1");
        prun.setEnvironmentVariable("WEBSHOT_PERF", "1");
        prun.setEnvironmentVariable("WEBSHOT_VH", "902");
        prun.setEnvironmentVariable("WEBSHOT_ALLOW_HOSTS", "none.invalid");
        prun.addArg(b.fmt("file://{s}", .{b.pathFromRoot("tools/testdata/web/perf/heavy.html")}));
        prun.addArg(b.pathJoin(&.{ b.install_prefix, "perf-heavy.ppm" }));
        prun.addArgs(&.{ "1920", "902" });
        if (b.args) |args| for (args) |arg| {
            // `zig build perf -- NAME=VALUE`: another switch for the run
            // (WEBSHOT_NOINC=1 for the numbers before).
            if (std.mem.indexOfScalar(u8, arg, '=')) |eq| prun.setEnvironmentVariable(arg[0..eq], arg[eq + 1 ..]);
        };
        // And the pinned fixture (tools/testdata/web/perf/pinned.html): a
        // translucent fixed header, two view-tall sticky columns, a feed
        // of cards with pictures; translucent columns, then opaque ones.
        // The page's scroll steps with the paint's profile, and the
        // window's moves ahead of a busy page.
        const pstep = b.step("perf", "Time style and layout on the standing heavy page (tools/testdata/web/perf/heavy.html), and scrolling on the pinned fixture");
        pstep.dependOn(&prun.step);
        for ([_][]const u8{ "", "opaque", "effects" }) |open_class| {
            const r = b.addRunArtifact(wexe);
            r.setEnvironmentVariable("WEBSHOT_SCRIPTS", "1");
            r.setEnvironmentVariable("WEBSHOT_SCROLLBENCH", "1");
            r.setEnvironmentVariable("WEBSHOT_VH", "902");
            r.setEnvironmentVariable("WEBSHOT_ALLOW_HOSTS", "none.invalid");
            if (open_class.len > 0) r.setEnvironmentVariable("WEBSHOT_OPEN", open_class);
            r.addArg(b.fmt("file://{s}", .{b.pathFromRoot("tools/testdata/web/perf/pinned.html")}));
            r.addArg(b.pathJoin(&.{ b.install_prefix, if (open_class.len > 0) b.fmt("perf-pinned-{s}.ppm", .{open_class}) else "perf-pinned.ppm" }));
            r.addArgs(&.{ "1920", "902" });
            r.step.dependOn(&prun.step);
            pstep.dependOn(&r.step);
        }
        // And the ticking fixture (tools/testdata/web/perf/ticking.html):
        // an opaque fixed header, a translucent fixed toolbar and a
        // translucent sticky sidebar a third of the view, scrolled with
        // three timer ticks laid out and painted between every two steps
        // — a counter far below, then one in the sidebar — each step's
        // pinned layers as the page made them before 2026-12-20 and now.
        for ([_][]const u8{ "tick", "tickPinned" }) |fn_name| {
            const r = b.addRunArtifact(wexe);
            r.setEnvironmentVariable("WEBSHOT_SCRIPTS", "1");
            r.setEnvironmentVariable("WEBSHOT_TICKBENCH", fn_name);
            r.setEnvironmentVariable("WEBSHOT_VH", "902");
            r.setEnvironmentVariable("WEBSHOT_ALLOW_HOSTS", "none.invalid");
            r.addArg(b.fmt("file://{s}", .{b.pathFromRoot("tools/testdata/web/perf/ticking.html")}));
            r.addArg(b.pathJoin(&.{ b.install_prefix, b.fmt("perf-ticking-{s}.ppm", .{fn_name}) }));
            r.addArgs(&.{ "1920", "902" });
            r.step.dependOn(&prun.step);
            pstep.dependOn(&r.step);
        }
    }

    // test262: the JavaScript engine against the conformance suite at its
    // pinned commit (tools/fetch-test262.sh fetches it; not part of
    // `check`, like `bench`): `zig build test262 -- [test/language/...]`.
    {
        const tlib = b.createModule(.{ .root_source_file = b.path("lib/lib.zig"), .target = host_target, .optimize = .ReleaseSafe });
        const tmod = b.createModule(.{ .root_source_file = b.path("tools/test262.zig"), .target = host_target, .optimize = .ReleaseSafe });
        tmod.addImport("mosslib", tlib);
        const texe = b.addExecutable(.{ .name = "test262", .root_module = tmod });
        const tinstall = b.addInstallArtifact(texe, .{});
        const trun = b.addRunArtifact(texe);
        trun.step.dependOn(&tinstall.step);
        if (b.args) |args| trun.addArgs(args);
        b.step("test262", "Run the JavaScript engine over test262 (fetch it first with tools/fetch-test262.sh)").dependOn(&trun.step);
    }

    // wpt: the page engine against WPT's testharness tests (the DOM,
    // events, custom elements, shadow trees, the script element) at the
    // pin tools/fetch-wpt.sh fetches; not part of `check`, like test262:
    // `zig build wpt -- [dom/nodes ...]`, floors in
    // tools/testdata/web/wpt-testharness.txt.
    {
        const wlib = b.createModule(.{ .root_source_file = b.path("lib/lib.zig"), .target = host_target, .optimize = .ReleaseSafe });
        const wmod = b.createModule(.{ .root_source_file = b.path("tools/wpt.zig"), .target = host_target, .optimize = .ReleaseSafe, .link_libc = true });
        wmod.addImport("mosslib", wlib);
        const wexe = b.addExecutable(.{ .name = "wpt", .root_module = wmod });
        const winstall = b.addInstallArtifact(wexe, .{});
        const wrun = b.addRunArtifact(wexe);
        wrun.step.dependOn(&winstall.step);
        if (b.args) |args| wrun.addArgs(args);
        b.step("wpt", "Run the page engine over WPT's testharness tests (fetch them first with tools/fetch-wpt.sh testharness)").dependOn(&wrun.step);
    }

    // ucdgen: distill the Unicode Character Database (tools/fetch-ucd.sh)
    // into lib/js/unicode.bin, the vendored tables the engine reads;
    // `zig build ucdgen -- bidi` writes lib/bidi_tables.zig (the
    // bidirectional algorithm's) from the system's /usr/share/unicode-data.
    {
        const umod = b.createModule(.{ .root_source_file = b.path("tools/ucdgen.zig"), .target = host_target, .optimize = .ReleaseSafe });
        const uexe = b.addExecutable(.{ .name = "ucdgen", .root_module = umod });
        const urun = b.addRunArtifact(uexe);
        if (b.args) |args| urun.addArgs(args);
        b.step("ucdgen", "Regenerate lib/js/unicode.bin from tools/testdata/ucd (`-- bidi`: lib/bidi_tables.zig; `-- grapheme`: lib/grapheme_tables.zig)").dependOn(&urun.step);
    }

    // shapediff: the shaper against hb-shape's expected runs, printing
    // what differs: `zig build shapediff -- [run-name-substring]`.
    {
        const slib = b.createModule(.{ .root_source_file = b.path("lib/lib.zig"), .target = host_target, .optimize = .ReleaseSafe });
        const smod = b.createModule(.{ .root_source_file = b.path("tools/shapediff.zig"), .target = host_target, .optimize = .ReleaseSafe });
        smod.addImport("mosslib", slib);
        const sexe = b.addExecutable(.{ .name = "shapediff", .root_module = smod });
        const srun = b.addRunArtifact(sexe);
        if (b.args) |args| srun.addArgs(args);
        b.step("shapediff", "Compare the shaper with hb-shape's expected runs (lib/shape/testdata)").dependOn(&srun.step);
    }

    // js: run JavaScript files on the host with the engine: `zig build js -- file.js`.
    {
        const jlib = b.createModule(.{ .root_source_file = b.path("lib/lib.zig"), .target = host_target, .optimize = .ReleaseSafe, .omit_frame_pointer = host_fp });
        const jmod = b.createModule(.{ .root_source_file = b.path("tools/js.zig"), .target = host_target, .optimize = .ReleaseSafe, .link_libc = true, .omit_frame_pointer = host_fp });
        jmod.addImport("mosslib", jlib);
        const jexe = b.addExecutable(.{ .name = "js", .root_module = jmod });
        const jinstall = b.addInstallArtifact(jexe, .{});
        const jrun = b.addRunArtifact(jexe);
        jrun.step.dependOn(&jinstall.step);
        if (b.args) |args| jrun.addArgs(args);
        b.step("js", "Run JavaScript files on the host with the engine").dependOn(&jrun.step);
    }

    // jsbench: the engine's own micro-benchmarks (bench/js/manifest.txt),
    // ReleaseSafe as the page domain is built: `zig build jsbench --
    // [NAME...]`, JSBENCH_SAVE/JSBENCH_BASE to compare two runs.
    {
        const jlib = b.createModule(.{ .root_source_file = b.path("lib/lib.zig"), .target = host_target, .optimize = .ReleaseSafe, .omit_frame_pointer = host_fp });
        const jmod = b.createModule(.{ .root_source_file = b.path("tools/jsbench.zig"), .target = host_target, .optimize = .ReleaseSafe, .link_libc = true, .omit_frame_pointer = host_fp });
        jmod.addImport("mosslib", jlib);
        const jexe = b.addExecutable(.{ .name = "jsbench", .root_module = jmod });
        const jinstall = b.addInstallArtifact(jexe, .{});
        const jrun = b.addRunArtifact(jexe);
        jrun.step.dependOn(&jinstall.step);
        jrun.setCwd(b.path("."));
        if (b.args) |args| jrun.addArgs(args);
        b.step("jsbench", "The JavaScript engine's micro-benchmarks (bench/js): a table, JSBENCH_SAVE/JSBENCH_BASE to compare").dependOn(&jrun.step);
    }

    // bench-js: the engine's bench row — Octane's Richards, DeltaBlue and
    // Crypto (tools/fetch-octane.sh, pinned) under Octane's own harness,
    // ReleaseFast, scores as Octane prints them (DESIGN's table).
    {
        const blib = b.createModule(.{ .root_source_file = b.path("lib/lib.zig"), .target = host_target, .optimize = .ReleaseFast });
        const bmod = b.createModule(.{ .root_source_file = b.path("tools/js.zig"), .target = host_target, .optimize = .ReleaseFast });
        bmod.addImport("mosslib", blib);
        const bexe = b.addExecutable(.{ .name = "moss-bench-js", .root_module = bmod });
        const brun = b.addRunArtifact(bexe);
        brun.addArgs(&.{ "tools/testdata/octane/base.js", "tools/testdata/octane/richards.js", "tools/testdata/octane/deltablue.js", "tools/testdata/octane/crypto.js", "tools/benchjs-driver.js", "tools/bench-small.js" });
        b.step("bench-js", "The JavaScript engine's bench row: Octane Richards, DeltaBlue, Crypto (fetch with tools/fetch-octane.sh)").dependOn(&brun.step);
    }

    const lib_test_mod = b.createModule(.{
        .root_source_file = b.path("lib/lib.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    // The unit file table (shared/units.zig) is read with the interpreter:
    // its tests are lib/units_test.zig's, which has both.
    lib_test_mod.addImport("shared", shared_test_mod);
    // `-Dlib-filter=text`: only lib/'s tests whose names hold it (a fast loop).
    const lib_filter = b.option([]const u8, "lib-filter", "Run only lib/ tests whose names contain this text");
    const lib_tests = b.addTest(.{ .root_module = lib_test_mod, .filters = if (lib_filter) |f| b.dupeStrings(&.{f}) else &.{} });
    const mossfs_test_mod = b.createModule(.{
        .root_source_file = b.path("user/mossfs.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    mossfs_test_mod.addImport("mosslib", lib_test_mod);
    const mossfs_tests = b.addTest(.{ .root_module = mossfs_test_mod });
    const editorfile_test_mod = b.createModule(.{
        .root_source_file = b.path("user/editorfile.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    editorfile_test_mod.addImport("shared", shared_test_mod);
    const editorfile_tests = b.addTest(.{ .root_module = editorfile_test_mod });
    const lineedit_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("user/lineedit.zig"),
        .target = host_target,
        .optimize = optimize,
        .imports = &.{.{ .name = "mosslib", .module = lib_test_mod }},
    }) });
    // The Terminal's text model (cells, clusters, the pool, wrapping).
    const term_test_mod = b.createModule(.{
        .root_source_file = b.path("user/term.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    term_test_mod.addImport("shared", shared_test_mod);
    term_test_mod.addImport("mosslib", lib_test_mod);
    const term_tests = b.addTest(.{ .root_module = term_test_mod });
    const medit_test_mod = b.createModule(.{
        .root_source_file = b.path("user/medit.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    medit_test_mod.addImport("shared", shared_test_mod);
    medit_test_mod.addImport("mosslib", lib_test_mod);
    const medit_tests = b.addTest(.{ .root_module = medit_test_mod });
    const guieval_test_mod = b.createModule(.{
        .root_source_file = b.path("user/guieval.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    guieval_test_mod.addImport("mosslib", lib_test_mod);
    const guieval_tests = b.addTest(.{ .root_module = guieval_test_mod });
    const test_step = b.step("test", "Run host-side unit tests");
    if (b.top_level_steps.get("cmdref-check")) |check| test_step.dependOn(&check.step);
    const check_filter_test_mod = b.createModule(.{
        .root_source_file = b.path("tools/check_filter.zig"),
        .target = host_target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = check_filter_test_mod })).step);
    test_step.dependOn(&b.addRunArtifact(guieval_tests).step);
    test_step.dependOn(&b.addRunArtifact(medit_tests).step);
    test_step.dependOn(&b.addRunArtifact(term_tests).step);
    test_step.dependOn(&b.addRunArtifact(editorfile_tests).step);
    test_step.dependOn(&b.addRunArtifact(lineedit_tests).step);
    test_step.dependOn(&b.addRunArtifact(shared_tests).step);
    test_step.dependOn(&b.addRunArtifact(dt_tests).step);
    test_step.dependOn(&b.addRunArtifact(keymap_tests).step);
    test_step.dependOn(&b.addRunArtifact(keymap_db_tests).step);
    test_step.dependOn(&b.addRunArtifact(fbcon_tests).step);
    test_step.dependOn(&b.addRunArtifact(refusalrun_tests).step);
    test_step.dependOn(&b.addRunArtifact(bcmgrants_tests).step);
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);
    test_step.dependOn(&b.addRunArtifact(mossfs_tests).step);
    // The TodoMVC corpus (lib/web/todomvc_test.zig: framework-built apps
    // from third_party/todomvc driven as a user would, plainly and under
    // collector stress): its own binary, so it runs beside the library's
    // tests rather than after them.
    const todomvc_tests = b.addTest(.{
        .root_module = b.createModule(.{ .root_source_file = b.path("lib/todomvc.zig"), .target = host_target, .optimize = optimize }),
        .filters = &.{"todomvc"},
    });
    test_step.dependOn(&b.addRunArtifact(todomvc_tests).step);
    b.step("todomvc", "Run the TodoMVC corpus alone (TODOMVC_ONLY, TODOMVC_GC_STRESS, TODOMVC_VERBOSE, TODOMVC_EVENTS)").dependOn(&b.addRunArtifact(todomvc_tests).step);
    // todomvc-bench: each app's session timed, ReleaseSafe as the page
    // domain is built (`bench: web todomvc-APP MS ms`; TODOMVC_TIMES, 5).
    {
        const tb = b.addTest(.{
            .root_module = b.createModule(.{ .root_source_file = b.path("lib/todomvc.zig"), .target = host_target, .optimize = .ReleaseSafe }),
            .filters = &.{"todomvc bench"},
        });
        const run = b.addRunArtifact(tb);
        run.setEnvironmentVariable("TODOMVC_TIMES", "5");
        run.has_side_effects = true;
        b.step("todomvc-bench", "Time each TodoMVC app's scripted session (the standing framework benchmark)").dependOn(&run.step);
    }

    // ------------------------------------------------------------- check
    // `zig build check`: one kernel variant per OS test (built in
    // parallel), then tools/runner.zig boots each under QEMU with the
    // right machine config and scores it by its serial markers. Tests
    // power themselves off after reporting, so runs are quick.
    const runner_mod = b.createModule(.{
        .root_source_file = b.path("tools/runner.zig"),
        .target = host_target,
        .optimize = .Debug,
    });
    // It lays out a partitioned disk for the system-volume row.
    runner_mod.addImport("parttable", b.createModule(.{ .root_source_file = b.path("lib/parttable.zig"), .target = host_target, .optimize = .Debug }));
    runner_mod.addImport("fat", b.createModule(.{ .root_source_file = b.path("lib/fat.zig"), .target = host_target, .optimize = .Debug }));
    // It signs the manifests the signed-update row's server offers.
    runner_mod.addImport("updatesig", b.createModule(.{ .root_source_file = b.path("lib/updatesig.zig"), .target = host_target, .optimize = .Debug }));
    const runner = b.addExecutable(.{ .name = "moss-check", .root_module = runner_mod });
    // The runner's own tests (log stamp stripping) ride with the host suite.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = runner_mod })).step);
    // Installed too, so one test can be run by hand:
    //   zig build -D<name>-test && zig-out/bin/moss-check <name> zig-out/bin/moss-kernel.bin
    b.installArtifact(runner);
    const run_check = b.addRunArtifact(runner);
    // The dot row's QEMU starts zig-out/bin/dot-responder: installed by
    // the gate itself, so a fresh checkout's first `check` has it.
    run_check.step.dependOn(&b.addInstallArtifact(dot_responder, .{}).step);
    run_check.step.dependOn(&b.addInstallArtifact(delay_responder, .{}).step);
    if (soak > 1) run_check.addArgs(&.{ "--repeat", b.fmt("{d}", .{soak}) });
    if (jobs > 0) run_check.addArgs(&.{ "--jobs", b.fmt("{d}", .{jobs}) });
    if (copies > 1) run_check.addArgs(&.{ "--copies", b.fmt("{d}", .{copies}) });
    if (lane > 0) run_check.addArgs(&.{ "--lane", b.fmt("{d}", .{lane}) });
    if (only) |o| run_check.addArgs(&.{ "--only", o });

    const all_test_opts = [_][]const u8{
        "panic_test",     "fault_test",      "sched_test",     "domain_test",
        "ipc_test",       "init_test",       "sandbox_test",   "flap_test",
        "blk_test",       "gpu_test",        "term_test",      "input_test",
        "seat_test",      "gseat_test",      "comp_test",      "focus_test",
        "trust_test",     "readers_test",    "gui_test",       "guilogin_test",
        "gtrust_test",    "gsession_test",   "lconsole_test",  "gisession_test",
        "fs_test",        "net_test",        "fabric_test",    "shell_test",
        "serial_test",    "rng_test",        "smmu_test",      "vm_test",
        "guest_test",     "vmnode_test",     "pan_test",       "cpu_test",
        "users_test",     "login_test",      "flogin_test",    "dot_test",
        "gboom_test",     "fontrescan_test", "ptr_test",       "pointer_test",
        "guiclick_test",  "fontscale_test",  "guishell_test",  "guishellro_test",
        "display_test",   "largetext_test",  "power_test",     "restart_test",
        "fabgui_test",    "fabsignal_test",  "locale_test",    "localeupd_test",
        "desktop_test",   "topbar_test",     "dock_test",      "listdemo_test",
        "explorer_test",  "browse_test",     "netbrowse_test", "cascade_test",
        "terminal_test",  "editor_test",     "activity_test",  "netconf_test",
        "console_test",   "nodes_test",      "nodevm_test",    "web_test",
        "webpage_test",   "browser_test",    "jsrun_test",     "acid3_test",
        "webfab_test",    "webexit_test",    "sysvol_test",    "install_test",
        "update_test",    "updkey_test",     "usb_test",       "usbhid_test",
        "firstboot_test", "passform_test",   "help_test",      "updgui_test",
        "keptring_test",  "notices_test",    "dnsfilter_test",
            "sitecheck_test", "bench_test",
    };
    const variants = [_][]const u8{
        "panic",     "fault",     "sched",     "domain",   "ipc",        "init",
        "sandbox",   "flap",      "blk",       "gpu",      "term",       "input",
        "seat",      "gseat",     "comp",      "focus",    "trust",      "readers",
        "gui",       "guilogin",  "gtrust",    "gsession", "lconsole",   "gisession",
        "fs",        "net",       "fabric",    "shell",    "rng",        "smmu",
        "vm",        "guest",     "vmnode",    "pan",      "cpu",        "users",
        "login",     "flogin",    "dot",       "gboom",    "fontrescan", "ptr",
        "pointer",   "guiclick",  "fontscale", "guishell", "guishellro", "display",
        "largetext", "power",     "restart",   "fabgui",   "fabsignal",  "locale",
        "localeupd", "desktop",   "topbar",    "dock",     "listdemo",   "explorer",
        "browse",    "netbrowse", "cascade",   "terminal", "editor",     "activity",
        "netconf",   "console",   "nodes",     "nodevm",   "web",        "webpage",
        "browser",   "jsrun",     "acid3",     "webfab",   "webexit",    "sysvol",
        "install",   "update",    "updkey",    "usb",      "usbhid",     "firstboot",
        "passform",  "help",      "updgui",    "keptring", "notices",
        "dnsfilter", "sitecheck", "bench",
    };
    // The same drills once more under a ReleaseSafe kernel (the `+rs`
    // rows): the optimizer reorders and merges what a Debug build leaves
    // in source order, so a race or a non-volatile register read shows up
    // here and nowhere else. The kernel-heavy drills, kept short.
    const release_variants = [_][]const u8{
        "sched", "domain", "ipc", "sandbox", "fs", "users",
    };
    const bigmem_variants = [_][]const u8{
        "sched", "domain", "blk", "fs", "net", "gui", "guest",
    };
    const gicv2_variants = [_][]const u8{
        "sched", "ipc", "blk", "fs", "net", "gui",
    };
    // The `+1x` rows (below): the drills whose session lays out the most
    // of the desktop at the user's scale, for about four drill-minutes.
    // `editor`, `explorer` and `terminal` boot no session (they run at
    // 1.0 already, so a row adds only the screen size), and `gfx` counts
    // costs, not layout; all four pass as `+1x` rows and are left out.
    // `browser` is here for its title row: at 1.0x its controls must be
    // in it (at the session's 1.5x the runtime may put them under it).
    const onex_variants = [_][]const u8{
        "guishell", "display", "guishellro", "firstboot", "desktop",
        "browser",
    };
    const Variant = struct {
        fn add(
            bb: *std.Build,
            run: ?*std.Build.Step.Run,
            vn: []const u8,
            label: []const u8,
            opt: std.builtin.OptimizeMode,
            target: std.Build.ResolvedTarget,
            shared: *std.Build.Module,
            blobs: std.Build.LazyPath,
            test_opts: []const []const u8,
            script: std.Build.LazyPath,
            port: std.Target.Cpu.Arch,
        ) std.Build.LazyPath {
            const vopts = bb.addOptions();
            const enabled = bb.fmt("{s}_test", .{vn});
            for (test_opts) |on| {
                vopts.addOption(bool, on, std.mem.eql(u8, on, enabled));
            }
            vopts.addOption(bool, "guest_kernel", false);
            const vmod = bb.createModule(.{
                .root_source_file = bb.path("kernel/main.zig"),
                .target = target,
                .optimize = opt,
                .code_model = if (port == .x86_64) .kernel else .small,
                .red_zone = if (port == .x86_64) false else null,
            });
            vmod.addImport("shared", shared);
            vmod.addOptions("build_options", vopts);
            vmod.addAnonymousImport("user_blobs", .{ .root_source_file = blobs });
            const vexe = bb.addExecutable(.{
                .name = bb.fmt("moss-check-{s}.elf", .{label}),
                .root_module = vmod,
                .use_llvm = if (port == .x86_64) true else null,
            });
            vexe.setLinkerScript(script);
            if (run) |r| r.addArg(label);
            // x86_64 boots the ELF through Limine; aarch64 the raw Image.
            if (port == .x86_64) {
                if (run) |r| r.addFileArg(vexe.getEmittedBin());
                return vexe.getEmittedBin();
            }
            const vbin = bb.addObjCopy(vexe.getEmittedBin(), .{
                .format = .bin,
                .basename = bb.fmt("moss-check-{s}.bin", .{label}),
            });
            if (run) |r| r.addFileArg(vbin.getOutput());
            return vbin.getOutput();
        }
    };
    // Both ports run every drill: aarch64 from the raw Image with
    // `-kernel`, x86_64 through OVMF and Limine (the smmu drill against
    // VT-d there, the hypervisor's against AMD-V).
    if (arch == .x86_64) {
        run_check.addArgs(&.{ "--arch", "x86_64", "--limine", limine_dir, "--ovmf", ovmf_code, "--ovmf-vars", ovmf_vars });
        if (force_tcg) run_check.addArg("--tcg");
        if (require_kvm) run_check.addArg("--require-kvm");
    }
    if (arch == .aarch64 and force_hvf) run_check.addArg("--hvf");
    for (variants) |vn| {
        const selected = check_filter.selected(only, vn);
        const interactive = arch == .aarch64 and (std.mem.eql(u8, vn, "shell") or std.mem.eql(u8, vn, "login"));
        if (!selected and !interactive) continue;
        // Interactive targets retain their own dependency without forcing
        // those kernels into a filtered check's build or argument list.
        const vbin = Variant.add(b, if (selected) run_check else null, vn, vn, optimize, kernel_target, shared_mod, user_blobs_src, &all_test_opts, linker_script, arch);
        if (arch != .aarch64) continue;
        // Plain `zig build run-shell` boots this variant — no flag needed.
        if (std.mem.eql(u8, vn, "shell")) {
            run_shell.addArg("-kernel");
            run_shell.addFileArg(vbin);
        }
        if (std.mem.eql(u8, vn, "login")) {
            run_login.addArg("-kernel");
            run_login.addFileArg(vbin);
        }
    }
    for (release_variants) |vn| {
        const label = b.fmt("{s}+rs", .{vn});
        if (!check_filter.selected(only, label)) continue;
        _ = Variant.add(b, run_check, vn, label, .ReleaseSafe, kernel_target, shared_mod, user_blobs_src, &all_test_opts, linker_script, arch);
    }
    // Rows that are another drill's kernel with a profile of their own
    // (the kernel watches the boot the same way; what runs is the
    // profile's): the notice preferences drill on the notices kernel.
    const reuse_rows = [_][2][]const u8{ .{ "gfx", "guishell" }, .{ "noticeprefs", "notices" }, .{ "noticehub", "notices" }, .{ "noticefab", "notices" }, .{ "noticetime", "notices" }, .{ "flipfake", "gui" }, .{ "flipbare", "gui" }, .{ "flipstand", "gui" }, .{ "fliplate", "gui" }, .{ "trial", "update" }, .{ "keys", "terminal" }, .{ "alttab", "desktop" }, .{ "webbar", "browser" } };
    for (reuse_rows) |row| {
        if (!check_filter.selected(only, row[0])) continue;
        _ = Variant.add(b, run_check, row[1], row[0], optimize, kernel_target, shared_mod, user_blobs_src, &all_test_opts, linker_script, arch);
    }
    // And on a GICv2 machine (the `+gicv2` rows, aarch64 only): the
    // interrupt controller real boards without a GICv3 have — the
    // Raspberry Pi 5's — which no other row would ever execute.
    // The serial console (aarch64 only: the platform UART is a
    // devicetree device), once on each interrupt controller.
    if (arch == .aarch64 and !force_hvf) for ([_][]const u8{ "serial", "serial+gicv2" }) |label| {
        if (!check_filter.selected(only, label)) continue;
        _ = Variant.add(b, run_check, "serial", label, optimize, kernel_target, shared_mod, user_blobs_src, &all_test_opts, linker_script, arch);
    };
    if (arch == .aarch64 and !force_hvf) for (gicv2_variants) |vn| {
        const label = b.fmt("{s}+gicv2", .{vn});
        if (!check_filter.selected(only, label)) continue;
        _ = Variant.add(b, run_check, vn, label, optimize, kernel_target, shared_mod, user_blobs_src, &all_test_opts, linker_script, arch);
    };
    // And with 6 GB of RAM (the `+6g` rows, both ports): memory above
    // 4 GB, which the frame allocator hands out first once the kernel's
    // page tables are live — page tables, kernel objects, user pages and
    // DMA buffers all land there, as they do on real machines and never
    // do in a 512 MB drill.
    if (!force_hvf) for (bigmem_variants) |vn| {
        const label = b.fmt("{s}+6g", .{vn});
        if (!check_filter.selected(only, label)) continue;
        _ = Variant.add(b, run_check, vn, label, optimize, kernel_target, shared_mod, user_blobs_src, &all_test_opts, linker_script, arch);
    };
    // And at 1.0× on a 1920×1080 monitor (the `+1x` rows, both ports):
    // the Raspberry Pi 5's desktop, where every other GUI row runs 1.5×
    // on 1280×1024. The archive's home skeleton says 1.0 (so the user's
    // saved scale is the system size from the first login) and the
    // runner gives QEMU's display a 1920×1080 native mode in its EDID.
    if (!force_hvf) for (onex_variants) |vn| {
        const label = b.fmt("{s}+1x", .{vn});
        if (!check_filter.selected(only, label)) continue;
        const kernel_of = for (reuse_rows) |row| {
            if (std.mem.eql(u8, row[0], vn)) break row[1];
        } else vn;
        _ = Variant.add(b, run_check, kernel_of, label, optimize, kernel_target, shared_mod, user_blobs_1x_src, &all_test_opts, linker_script, arch);
    };
    // The gate: every drill and the suffixed rows, on whichever port -Darch names.
    const check_step = b.step("check", "Run the full OS test suite in QEMU (plus host unit tests); -Darch=x86_64 runs it on the x86_64 port");
    // The host tests ride with the whole gate, and not with a part of
    // it: they take forty seconds, and `-Donly=ipc`, a drill of one
    // second run to see a change, waited for them every time (as did
    // every round of a flaky hunt). `-Dhost-tests=false` leaves them
    // out of a whole run too, for the second architecture's check
    // when the first has run them.
    if (host_tests) check_step.dependOn(test_step);
    check_step.dependOn(&run_check.step);
}

/// Every .msh file under boot/ and lib/msh/ (the standard library),
/// sorted, as build-root-relative paths.
const BoardId = enum(u8) { virt, rpi5 };

/// The aarch64 linker script for one board: its BOARD_* symbols, then
/// kernel/arch/aarch64/linker.ld. The ids are board.zig's.
fn boardScript(b: *std.Build, id: BoardId) std.Build.LazyPath {
    const defs = switch (id) {
        // QEMU virt: RAM from 1GB; the PL011 at 0x09000000 (in the first
        // GB, with the GIC) on a 24 MHz clock.
        .virt =>
        \\BOARD_ID = 0;
        \\BOARD_RAM_BASE = 0x40000000;
        \\BOARD_UART_PHYS = 0x09000000;
        \\BOARD_UART_CLOCK = 24000000;
        \\BOARD_DEV_L1 = 0;
        \\
        ,
        // Raspberry Pi 5 (bcm2712.dtsi): RAM from 0 (firmware keeps the
        // first 0x80000); uart10, the debug connector's PL011, at
        // soc + 0x7d001000 = 0x10_7d00_1000 — the 66th GB, which also
        // holds the GIC-400. Its clock is 44.2368 MHz as the bootloader
        // leaves it (divisor 24.0 at 115200, read on the board), not the
        // 9.216 MHz the tree's clk_uart states.
        .rpi5 =>
        \\BOARD_ID = 1;
        \\BOARD_RAM_BASE = 0;
        \\BOARD_UART_PHYS = 0x107d001000;
        \\BOARD_UART_CLOCK = 44236800;
        \\BOARD_DEV_L1 = 65;
        \\
        ,
    };
    const wf = b.addWriteFiles();
    return wf.add(b.fmt("linker-{s}.ld", .{@tagName(id)}), b.fmt("{s}{s}", .{ defs, @embedFile("kernel/arch/aarch64/linker.ld") }));
}

/// The documentation's pages in one folder: the names of its *.md, sorted.
fn docPages(b: *std.Build, folder: []const u8) []const []const u8 {
    return filesEnding(b, folder, ".md");
}

fn filesEnding(b: *std.Build, folder: []const u8, ending: []const u8) []const []const u8 {
    const io = b.graph.io;
    var found: std.ArrayList([]const u8) = .empty;
    var dir = b.build_root.handle.openDir(io, folder, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch @panic("listing docs/")) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ending)) continue;
        found.append(b.allocator, b.dupe(e.name)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, found.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return found.items;
}

fn mshFiles(b: *std.Build) []const []const u8 {
    const io = b.graph.io;
    var found: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "boot", "lib/msh" }) |root| {
        var dir = b.build_root.handle.openDir(io, root, .{ .iterate = true }) catch @panic("boot/ or lib/msh/ missing");
        defer dir.close(io);
        var walker = dir.walk(b.allocator) catch @panic("OOM");
        defer walker.deinit();
        while (walker.next(io) catch @panic("walking the .msh trees")) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.basename, ".msh")) continue;
            found.append(b.allocator, b.fmt("{s}/{s}", .{ root, e.path })) catch @panic("OOM");
        }
    }
    std.mem.sort([]const u8, found.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return found.items;
}
