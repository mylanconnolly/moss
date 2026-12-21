//! The OS test runner: boots each test's kernel variant under QEMU with the
//! right machine configuration, watches its serial log for PASS / panic
//! markers, and enforces timeouts. Tests power themselves off (PSCI) after
//! reporting, so the normal case is a clean QEMU exit within seconds.
//!
//! Invoked by `zig build check` with (name, kernel.bin) argument pairs,
//! after optional flags: `--repeat N` runs every test N times (a soak for
//! intermittent failures; the first failure stops that test and leaves
//! its log), `--only a,b` runs only the named tests. A name may carry a
//! `+rs` suffix — the same spec booting a ReleaseSafe kernel; logs and
//! disks take the full label so the two passes never share files.
//! To add a test: give it a self-terminating driver with a unique
//! "<name>-test: PASS" line, add the build variant in build.zig, and a Spec
//! here.

const std = @import("std");
const Io = std.Io;

const Kind = enum { usb, usbhid, firstboot, passform, plain, blk, net, cluster, shell, vmnode, login, flogin, dot, gpu, term, input, seat, gseat, comp, focus, trust, readers, gui, guilogin, gtrust, gsession, lconsole, gisession, gboom, ptr, pointer, guiclick, guishell, guishellro, display, largetext, fabgui, fabsignal, localeupd, desktop, topbar, dock, listdemo, explorer, browse, netbrowse, cascade, terminal, editor, power, restart, activity, netconf, console, nodes, nodevm, web, browser, webbar, webfab, webexit, serial, sysvol, install, update, help, updgui, keptring, notices, noticeprefs, noticehub, noticefab, noticetime, gfx, flipfake, flipstand, fliplate, trial, keys, alttab, restricted };

/// The system partition's own GUID on the sysvol row's disk.
const sysvol_root = "5a5a5a5a-5a5a-5a5a-5a5a-5a5a5a5a5a5a";

const Spec = struct {
    name: []const u8,
    kind: Kind = .plain,
    pass: []const u8,
    /// Additional marker that must also appear.
    extra: ?[]const u8 = null,
    /// Marker required on every run (persistence runs included).
    always_extra: ?[]const u8 = null,
    /// A further marker that must also appear (a third required substring).
    extra2: ?[]const u8 = null,
    /// A fourth line the log must carry.
    extra3: ?[]const u8 = null,
    /// A fifth.
    extra4: ?[]const u8 = null,
    /// A sixth.
    extra5: ?[]const u8 = null,
    /// A seventh.
    extra6: ?[]const u8 = null,
    /// An eighth, a ninth and a tenth.
    extra7: ?[]const u8 = null,
    extra8: ?[]const u8 = null,
    extra9: ?[]const u8 = null,
    /// A line the log must NOT carry (a program told to keep quiet).
    absent: ?[]const u8 = null,
    /// For panic-path tests, "KERNEL PANIC" is the point, not a failure.
    panic_is_failure: bool = true,
    /// Second run on the same disk (persistence); this marker must appear.
    second_run_extra: ?[]const u8 = null,
    /// The second run is the same machine after a warm reset (memory
    /// kept, as a restart or a panic with `panic=reset` leaves it): one
    /// QEMU, one log, the second run reading what follows the first
    /// run's pass line.
    warm: bool = false,
    /// Boot arguments (QEMU -append): the unit-file drills pick a profile.
    append: ?[]const u8 = null,
    timeout_s: u64 = 90,
    /// The x86_64 port's markers where they differ (its fault dump).
    pass_x86: ?[]const u8 = null,
    extra_x86: ?[]const u8 = null,
};

/// Which port the kernels under test are (`--arch`): the QEMU machine,
/// the boot method and a drill's markers follow it.
const Arch = enum { aarch64, x86_64 };
var target_arch: Arch = .aarch64;
var limine_dir: []const u8 = "/usr/share/limine";
/// `--tcg`: software emulation even where KVM exists — the way to run
/// the x86_64 drills on a CPU model the host's KVM does not offer (PCIDs
/// on a host kernel that hid them, say).
var force_tcg: bool = false;
/// Validation on a KVM runner must fail rather than silently use TCG.
var require_kvm: bool = false;
/// `--hvf` (aarch64): Hypervisor.framework instead of TCG — `-cpu host`,
/// no EL2 for the guest (HVF has no nested virtualization), so the
/// hypervisor drills are not for this mode. Ten times the speed of TCG;
/// the way to see what a drill does at the speed a user would run it.
var force_hvf: bool = false;
var ovmf_code: []const u8 = "/usr/share/qemu/edk2-x86_64-code.fd";
var ovmf_vars: []const u8 = "/usr/share/qemu/edk2-i386-vars.fd";

const specs = [_]Spec{
    .{ .name = "panic", .pass = "KERNEL PANIC: panic test requested", .panic_is_failure = false, .extra_x86 = "fbcon: on the framebuffer" },
    .{ .name = "fault", .pass = "!! EXCEPTION: cur_spx_sync", .extra = "far=0xffffff7fdead0000", .panic_is_failure = false, .pass_x86 = "!! EXCEPTION: vector 14 — page fault", .extra_x86 = "cr2=0xffffff7fdead0000" },
    .{ .name = "pan", .pass = "privileged access to user memory refused (PAN)", .extra = "pan-test: touching the caller's buffer outside a uaccess window", .panic_is_failure = false, .pass_x86 = "privileged access to user memory refused (SMAP)" },
    .{ .name = "sched", .pass = "sched-test: PASS" },
    .{ .name = "cpu", .pass = "cpu-test: PASS", .extra = "a second reservation of core 3 refused", .timeout_s = 90 },
    .{ .name = "domain", .pass = "domain-test: PASS", .extra = "domain memprobe: touched uncommitted memory at", .extra2 = "domain-test: commit/decommit round trips balanced up the chain" },
    .{ .name = "ipc", .pass = "ipc-test: PASS" },
    .{ .name = "init", .pass = "init-test: PASS" },
    .{ .name = "sandbox", .pass = "sandbox-test: PASS" },
    .{ .name = "flap", .pass = "flap-test: PASS" },
    .{
        .name = "blk",
        .kind = .blk,
        .pass = "blk-test: PASS",
        .extra = "blkuser: ring speedup",
        .always_extra = "partdrill: the partition named at boot (root=) was found by its GUID",
        .extra2 = "sdhci: a card of 4 GB",
        .extra3 = "partdrill: PASS (nvme)",
        // How much is said (shared.LogLevel): the boot says `quiet`, so
        // init and every unit keep to warnings — but for the four it
        // names in `debug=`, whose lines are this drill's markers, and
        // of which nvme says the one thing it only says when debugged.
        .extra4 = "nvme: debug: where each 1024 commands' time went will be said",
        .absent = "init: started unit",
        .append = "profile=blk root=05050505-0505-0505-0505-050505050505 quiet debug=blk,partdrill,sdhci,nvme",
    },
    .{ .name = "gpu", .kind = .gpu, .pass = "gpu-test: PASS", .extra = "gpu: surface committed", .append = "profile=gpu" },
    .{ .name = "term", .kind = .term, .pass = "term-test: PASS", .extra = "term: rendered", .always_extra = "fontsvc: hinting 'IBM Plex Mono'", .append = "profile=term" },
    // The USB drill: the host controller's driver reads the keyboard
    // that is there, then a tablet the runner plugs in and pulls out.
    .{ .name = "usbhid", .kind = .usbhid, .pass = "usbhid-test: PASS", .extra = "usbhid: the pointer moved", .always_extra = "keysvc: the key a was typed", .extra2 = "usbhid: the left button was pressed", .extra3 = "keysvc: the held key b repeated", .append = "profile=usbhid" },
    .{ .name = "usb", .kind = .usb, .pass = "usb-test: PASS", .extra = "usb: a second device was plugged in and read", .always_extra = "\"QEMU USB Keyboard\" by \"QEMU\"", .extra2 = "usb: it was pulled out and forgotten", .append = "profile=usb" },
    .{ .name = "input", .kind = .input, .pass = "input-test: PASS", .extra = "input: key", .append = "profile=input" },
    .{ .name = "ptr", .kind = .ptr, .pass = "ptr-test: PASS", .extra = "ptr: click", .append = "profile=ptr", .timeout_s = 120 },
    .{ .name = "pointer", .kind = .pointer, .pass = "pointer-test: PASS", .extra = "pointer: click", .append = "profile=pointer", .timeout_s = 120 },
    .{ .name = "guiclick", .kind = .guiclick, .pass = "guiclick-test: PASS", .extra = "gui: done count=1", .append = "profile=guiclick", .timeout_s = 120 },
    .{ .name = "listdemo", .kind = .listdemo, .pass = "listdemo-test: PASS", .extra = "gui: list items", .append = "profile=listdemo", .timeout_s = 120 },
    .{ .name = "explorer", .kind = .explorer, .pass = "explorer-test: PASS", .extra = "gui: list files", .append = "profile=explorer", .timeout_s = 120 },
    .{ .name = "netconf", .kind = .netconf, .pass = "netconf-test: PASS", .extra = "netconf: net1 echoed", .always_extra = "netsvc: net0 dhcp bound 10.0.2.15/24 via 10.0.2.2", .extra2 = "netconf: net1 leased again", .second_run_extra = "netsvc: settings read from conf/app/net.msh", .append = "profile=netconf" },
    .{ .name = "activity", .kind = .activity, .pass = "activity-test: PASS", .extra = "activity: stop win-beta ok=true", .always_extra = "init: stopped by request: win-beta", .extra2 = "win-alpha: closed", .append = "profile=activity", .timeout_s = 120 },
    // The same update through the window: an administrator's Software
    // Update asks the fixture's server, is offered drill-5, installs it
    // through the update service, and the runner reads the partition.
    .{ .name = "updgui", .kind = .updgui, .pass = "updgui-test: PASS", .extra = "softupdate: installed drill-5", .always_extra = "softupdate: closed", .extra2 = "sysupdate: drill-5 (NOT signed) is on the boot partition", .append = "profile=updgui unattended root=" ++ sysvol_root, .timeout_s = 180 },
    .{ .name = "help", .kind = .help, .pass = "help-test: PASS", .extra = "webpage: loading http://docs.moss.internal/getting-started", .always_extra = "help: closed", .append = "profile=help", .timeout_s = 180 },
    .{ .name = "console", .kind = .console, .pass = "console-test: PASS", .extra = "console: filter 'fontsvc'", .always_extra = "console: paused", .extra2 = "console: closed", .append = "profile=console", .timeout_s = 120 },
    .{ .name = "nodes", .kind = .nodes, .pass = "nodes-test: PASS", .extra = "fab: remote node=1 ok=true", .always_extra = "nodes: members=2 up=2", .extra2 = "nodes: closed", .append = "profile=nodes", .timeout_s = 180 },
    .{ .name = "nodevm", .kind = .nodevm, .pass = "nodevm-test: PASS", .extra = "fab: remote node=2 ok=true", .always_extra = "init: stopped by request: vmnode", .extra2 = "nodes: closed", .append = "profile=nodevm", .timeout_s = 240 },
    .{ .name = "alttab", .kind = .alttab, .pass = "desktop-test: PASS", .extra = "comp: walk committed on", .append = "profile=alttab", .timeout_s = 120 },
    .{ .name = "desktop", .kind = .desktop, .pass = "desktop-test: PASS", .extra = "gui: Alpha moved to", .always_extra = "comp: surface raised", .extra2 = "win-beta: closed", .append = "profile=desktop", .timeout_s = 120 },
    .{ .name = "topbar", .kind = .topbar, .pass = "topbar-test: PASS", .extra = "topbar: exit note=logging out", .always_extra = "topbar: popup at", .append = "profile=topbar", .timeout_s = 120 },
    .{ .name = "dock", .kind = .dock, .pass = "dock-test: PASS", .extra = "dock: activate win-alpha", .always_extra = "win-alpha: closed", .append = "profile=dock", .timeout_s = 120 },
    .{ .name = "fontscale", .pass = "fontscale-test: PASS", .extra = "fontpush: login ui=24px", .always_extra = "fontsvc: reconfigured (ui 24px, scale 1.50)", .extra2 = "fontpush: logout ui=16px", .extra3 = "fontpush: Korean, Armenian, Georgian, Amharic, Tifinagh and Ol Chiki drawn, none a box", .extra4 = "fontpush: Hindi, Tamil, Thai and Burmese syllables shaped, each one cluster", .extra5 = "fontpush: Hebrew and Arabic laid out right to left, in display order, Arabic joined", .extra6 = "fontpush: Tibetan and Syloti Nagri stacks one glyph, Thaana right to left, Syriac and N'Ko joined", .append = "profile=fontscale", .timeout_s = 120 },
    .{ .name = "seat", .kind = .seat, .pass = "seat-test: PASS", .extra = "gsh: line hi", .append = "profile=seat" },
    .{ .name = "gseat", .kind = .gseat, .pass = "gseat-test: PASS", .extra = "msh: up, serving the console", .append = "profile=gseat", .timeout_s = 120 },
    .{ .name = "comp", .kind = .comp, .pass = "comp-test: PASS", .extra = "comp: surfaces up", .extra2 = "compcli: top layer refused to a client, granted to chrome", .append = "profile=comp" },
    .{ .name = "focus", .kind = .focus, .pass = "focus-test: PASS", .extra = "focus: ok", .append = "profile=focus" },
    .{ .name = "trust", .kind = .trust, .pass = "trust-test: PASS", .extra = "trust: ok", .append = "profile=trust" },
    .{ .name = "readers", .kind = .readers, .pass = "readers-test: PASS", .extra = "mover: done", .extra2 = "mover: deferred tick retained", .append = "profile=readers" },
    .{ .name = "gui", .kind = .gui, .pass = "gui-test: PASS", .extra = "gui: done count=1", .append = "profile=gui" },
    .{ .name = "guilogin", .kind = .guilogin, .pass = "guilogin-test: PASS", .extra = "gui: login who=alice", .append = "profile=guilogin" },
    .{ .name = "gtrust", .kind = .gtrust, .pass = "gtrust-test: PASS", .extra = "gui: tlogin who=alice header=refused: gui: a trusted window has no header", .append = "profile=gtrust" },
    // The passphrase form, two boots of one disk: a new volume's
    // passphrase chosen at the form (typed twice); then a wrong one
    // refused there and the right one taken.
    .{ .name = "passform", .kind = .passform, .pass = "passform-test: PASS", .extra = "sysvol: a new key record written", .always_extra = "passform: done; the form is down", .second_run_extra = "sysvol: the key record opened", .append = "profile=passform root=" ++ sysvol_root, .timeout_s = 180 },
    .{ .name = "firstboot", .kind = .firstboot, .pass = "firstboot-test: PASS", .extra = "gui: session ok who=ada", .always_extra = "usersvc: the first user, an administrator: ada", .append = "profile=firstboot", .timeout_s = 120 },
    .{ .name = "gsession", .kind = .gsession, .pass = "gsession-test: PASS", .extra = "gui: session ok who=alice", .append = "profile=gsession", .timeout_s = 120 },
    .{ .name = "lconsole", .kind = .lconsole, .pass = "lconsole-test: PASS", .extra = "login: session ok who=alice", .append = "profile=lconsole", .timeout_s = 120 },
    .{ .name = "gisession", .kind = .gisession, .pass = "gisession-test: PASS", .extra = "gui: session ok who=alice", .append = "profile=gisession", .timeout_s = 120 },
    // Two boots of one disk: the first is stopped hard a second after
    // the update crashes (no shutdown, no flush), and the second reads the
    // crash back from the log keeper's copy of the first.
    .{ .name = "gboom", .kind = .gboom, .pass = "gboom-test: PASS", .extra = "gui: session survived count=1", .second_run_extra = "logcheck: boot 1 has its crash kept: yes", .append = "profile=gboom", .timeout_s = 120 },
    .{ .name = "guishell", .kind = .guishell, .pass = "guishell-test: PASS", .extra = "dock: activate settings", .always_extra = "settings: admin=true", .extra2 = "topbar: exit note=logging out", .extra3 = "netroute: leased path echoed", .append = "profile=guishell", .timeout_s = 240 },
    .{ .name = "guishellro", .kind = .guishellro, .pass = "guishellro-test: PASS", .extra = "settings: admin=false", .always_extra = "settings: system read-only", .extra2 = "topbar: exit note=logging out", .append = "profile=guishell", .timeout_s = 120 },
    .{ .name = "display", .kind = .display, .pass = "display-test: PASS", .extra = "gpu: output 1920x1080", .always_extra = "display: mode confirmed", .extra2 = "topbar: exit note=logging out", .append = "profile=guishell", .timeout_s = 120 },
    .{ .name = "power", .kind = .power, .pass = "power-test: PASS", .extra = "users: session asked to shut down", .always_extra = "power-test: powered off by request", .extra2 = "init: power request: off", .append = "profile=guishell", .timeout_s = 120 },
    // Two boots of one disk: Restart, then the log keeper's copy of the
    // first boot read back in Logs by an administrator, and Restart again.
    // Three boots of one machine with `panic=reset`: an early panic the
    // log keeper never saw, a late one it had mostly kept (halted by the
    // loop guard; the runner resets it), and a third boot that reads
    // both back from the kept log.
    .{ .name = "keptring", .kind = .keptring, .pass = "keptring-test: PASS", .extra = "keptcheck: done", .panic_is_failure = false, .append = "profile=keptring panic=reset", .timeout_s = 240 },
    .{ .name = "noticehub", .kind = .noticehub, .pass = "notices-test: PASS", .extra = "noticehub-door: done", .always_extra = "noticehub-door: session ended for bob", .absent = "hubcheck: FAIL", .append = "profile=noticehub", .timeout_s = 240 },
    // Two nodes: node 2 exports its machine notices, node 1 follows it,
    // and alice's session on node 1 sees them named by the node.
    .{ .name = "noticefab", .kind = .noticefab, .pass = "notices-test: PASS", .extra = "noticefab-door: done", .always_extra = "noticefab-door: session ended for alice", .extra2 = "fabcheck: done", .append = "profile=noticefab", .timeout_s = 300 },
    .{ .name = "noticeprefs", .kind = .noticeprefs, .pass = "notices-test: PASS", .extra = "noticeprefs-door: done", .always_extra = "prefcheck: found quiet=true muted=prefcheck", .append = "profile=noticeprefs", .timeout_s = 240 },
    // Notices set for a later time (round 6): alice twice; a script's
    // notice comes after it exits, the Clock's timer comes with the Clock
    // closed and do not disturb on, and what the first session left comes
    // in the second.
    .{ .name = "noticetime", .kind = .noticetime, .pass = "notices-test: PASS", .extra = "noticetime-door: done", .always_extra = "noticetime-door: session ended for alice", .extra2 = "timecheck: second session done", .append = "profile=noticetime", .timeout_s = 300 },
    .{ .name = "notices", .kind = .notices, .pass = "notices-test: PASS", .extra = "notices-door: done", .always_extra = "notices-door: session ended for bob", .append = "profile=notices", .timeout_s = 240 },
    .{ .name = "restart", .kind = .restart, .pass = "restart-test: restart requested; resetting", .extra = "users: session asked to restart", .always_extra = "root: init ended for a restart", .extra2 = "init: power request: restart", .second_run_extra = "console: saved boot-1-log.txt", .append = "profile=guishell", .timeout_s = 180, .warm = true },
    .{ .name = "largetext", .kind = .largetext, .pass = "largetext-test: PASS", .extra = "ui 48px, scale 3.00", .always_extra = "editor: exit", .extra2 = "topbar: exit note=logging out", .append = "profile=guishell", .timeout_s = 120 },
    .{ .name = "fabgui", .kind = .fabgui, .pass = "fabgui-test: PASS", .extra = "fabgui: done count=2", .append = "profile=fabgui", .timeout_s = 180 },
    .{ .name = "fabsignal", .kind = .fabsignal, .pass = "fabsignal-test: PASS", .extra = "fabsig: woke bits=5", .append = "profile=fabsig", .timeout_s = 180 },
    .{ .name = "browse", .kind = .browse, .pass = "browse-test: PASS", .extra = "browse: node 2 root has", .append = "profile=browse", .timeout_s = 180 },
    .{ .name = "netbrowse", .kind = .netbrowse, .pass = "netbrowse-test: PASS", .extra = "node=1 rows=", .append = "profile=netbrowse", .timeout_s = 180 },
    .{ .name = "cascade", .kind = .cascade, .pass = "cascade-test: PASS", .extra = "win-mid: closed", .append = "profile=cascade", .timeout_s = 120 },
    .{ .name = "editor", .kind = .editor, .pass = "editor-test: PASS", .extra = "editor: exit", .append = "profile=editor", .timeout_s = 120 },
    // The drawing path's costs, counted (`debug=gfx`): alice's desktop,
    // a workload at a time, and the compositor's own check after each
    // burst that partial updates left no stale pixel. The guishell kernel.
    // Display stage 2's present path under QEMU: the compositor flips
    // between two buffers through the display driver running on its
    // software model of the Pi's controller (hvsfake), answers the keep
    // question (the runner presses Enter), 32 bits after 5-6-5, and
    // after twelve flips the model's frame counter stops: the driver's
    // watch puts the firmware's list back and the compositor goes back
    // to drawing as before, on the same boot. `debug=gfx` checks the
    // buffer on the screen against the composed picture after each
    // burst: no stale pixel across flips.
    .{ .name = "flipfake", .kind = .flipfake, .pass = "gui-test: PASS", .extra = "flip: done count=12", .always_extra = "hvs: KEPT", .extra2 = "gfx: verify flip clean", .extra3 = "gpu: back on the screen as before (the driver put the firmware's picture back", .extra4 = "gpu: 32 bits a pixel through the flips", .extra5 = "hvs: repair at 2048, each word written again alone, read after 0 ms, 3 ms, a frame, 3 ms: word 2068: stuck on try 1;", .extra6 = "changed since it was written: 1 word(s): +20 (2260) read 20000000 wrote b0b0b0b0; written again: verified", .extra7 = "re-reads; not changes): ", .extra8 = "hvs: watch during the trial: the first ", .extra9 = "hvs: trial summary (at keep): misreads (a read wrong, then right; not changes): ", .absent = "gfx: verify flip STALE", .append = "profile=flipfake debug=gfx", .timeout_s = 240 },
    // The same drill with the compositor given no font service: the keep
    // question is the built-in box, and the log says why (flipfakeDrive
    // checks which box by the drill's name, and its pixels).
    .{ .name = "flipbare", .kind = .flipfake, .pass = "gui-test: PASS", .extra = "flip: done count=12", .always_extra = "hvs: KEPT", .extra2 = "gpu: the keep question in the built-in box (no font service was given to the compositor)", .extra3 = "hvs: DMA confined by iommu@5200 (at this driver's ask)", .extra4 = "hvs: at keep: iommu@5200 on, 0 refusals since it was switched on", .extra5 = "hvs: 170 ms (about 10 frames) of the firmware's list read through iommu@5200 with no refusal", .extra6 = "gpu: each present goes out as soon as a frame is owed: the display driver offers no frame clock", .absent = "gfx: verify flip STALE", .append = "profile=flipbare debug=gfx", .timeout_s = 240 },
    // The standing display (DESIGN, "The standing display"): four boots
    // of one disk on the model, each pressing flip-drill's button to its
    // end. See runFlipStand.
    .{ .name = "flipstand", .kind = .flipstand, .pass = "gui-test: PASS", .append = "profile=flipstand", .timeout_s = 240 },
    // A present timed to the frame and the vertical blank's interrupt
    // asleep while idle (DESIGN, "A present timed to the frame", "The
    // interrupt sleeps"): two boots of one disk on the model (the
    // hvslate trial's configuration). See runFlipLate.
    .{ .name = "fliplate", .kind = .fliplate, .pass = "gui-test: PASS", .append = "profile=fliplate debug=gfx,hvsfake-late", .timeout_s = 240 },
    // The one-boot trial (`try=NAME`, `trial: NAME`), three boots of one
    // disk with the runner as the firmware: each boot's arguments are
    // the boot partition's cmdline.txt. See runTrial.
    .{ .name = "trial", .kind = .trial, .pass = "update-test: PASS", .append = "profile=trial unattended root=" ++ sysvol_root, .timeout_s = 180 },
    .{ .name = "gfx", .kind = .gfx, .pass = "guishell-test: PASS", .extra = "gfx: verify clean", .always_extra = "gfx: burst frames=", .extra2 = "topbar: exit note=logging out", .absent = "gfx: verify STALE", .append = "profile=guishell debug=gfx", .timeout_s = 300 },
    .{ .name = "terminal", .kind = .terminal, .pass = "terminal-test: PASS", .extra = "term: console up", .append = "profile=terminal debug=term", .timeout_s = 150 },
    // The keyboard (the terminal's kernel, profile keys): typed into the
    // Terminal on six layouts by Control-Alt-Space, with dead keys, the
    // Compose key, sticky keys, repeat counted, a shortcut on AZERTY and
    // on Russian, and the keyboard service stopped at the end.
    .{ .name = "keys", .kind = .keys, .pass = "terminal-test: PASS", .extra = "comp: the keyboard service is not answering", .always_extra = "keysvc: now typing in(deva)", .append = "profile=keys debug=keysvc", .timeout_s = 150 },
    .{ .name = "locale", .kind = .blk, .pass = "locale-test: PASS", .extra = "loc de-DE: 1.234,56", .always_extra = "loc en-US: 1,234.56", .extra2 = "locale: CLDR 48.2.0 formatted", .extra3 = "zones: tzdata 2026f, 313 zones; Kolkata 19800 IST", .append = "profile=locale", .timeout_s = 120 },
    // The machine's choice of resolvers: on a restricted network a
    // Quad9 chosen in the drill is silent, and nothing leaves the host.
    .{ .name = "dnsfilter", .kind = .restricted, .pass = "dnsfilter-test: PASS", .extra = "dnsfilter: PASS", .always_extra = "netsvc: resolver choice quad9 (set by an administrator): 9.9.9.9", .extra2 = "dnsfilter: bad.moss.test blocked", .append = "profile=dnsfilter", .timeout_s = 180 },
    // The list service: lists fetched from the fixture server on
    // loopback, compiled and asked, on the same restricted network.
    .{ .name = "sitecheck", .kind = .restricted, .pass = "sitecheck-test: PASS", .extra = "sitecheck: PASS", .always_extra = "sitecheck-ask: done", .extra2 = "sitecheck: big: 2000000 entries", .extra3 = "sitecheck: generation 2 replaced generation 1", .append = "profile=sitecheck", .timeout_s = 900 },
    // bench: the machine and pixels groups complete on a quiet system,
    // and a shared buffer blends as fast as the domain's own memory.
    .{ .name = "bench", .pass = "bench-test: PASS", .extra = "bench: drill ok", .always_extra = "bench: pixels blend-8M-shm", .append = "profile=bench", .timeout_s = 240 },
    .{ .name = "localeupd", .kind = .localeupd, .pass = "localeupd-test: PASS", .extra = "localeupd: installed CLDR 48.2.0-upd", .append = "profile=localeupd", .timeout_s = 120 },
    .{ .name = "fontrescan", .kind = .blk, .pass = "fontrescan-test: PASS", .extra = "IBM Plex Serif' (fs)", .always_extra = "Source Code Pro' (fs)", .extra2 = "Source Code Pro ExtraLight' (fs)", .append = "profile=fontrescan", .timeout_s = 120 },
    .{ .name = "smmu", .kind = .blk, .pass = "smmu-test: PASS", .extra = "smmu: DMA refused", .extra_x86 = "vtd: DMA refused" },
    .{ .name = "vm", .pass = "vm-test: PASS", .extra = "guest> guest: tick 3" },
    .{ .name = "guest", .pass = "guest-test: PASS", .extra = "guest| [info ] smp: 4 cores online", .always_extra = "guest-hello: hello from EL0, inside a moss guest of moss" },
    .{ .name = "vmnode", .kind = .vmnode, .pass = "vmnode-test: PASS", .extra = "fabric-test: node 2 joined the fabric via seed 1", .always_extra = "guest| [info ] smp: 4 cores online", .timeout_s = 180 },
    // The fs drill again, on a partition of a GPT disk the runner lays
    // out: found by the GUID in `root=`, opened by the key service with
    // the archive's passphrase (`unattended`), and opened again on the
    // second run.
    .{
        .name = "sysvol",
        .kind = .sysvol,
        .pass = "sysvol-test: PASS",
        .extra = "sysvol: a new key record written",
        .always_extra = "alice: v2 ops verified",
        .extra2 = "init: the system partition named at boot is on blk-parts",
        .second_run_extra = "sysvol: the key record opened",
        .append = "profile=fs unattended root=" ++ sysvol_root,
        .timeout_s = 180,
    },
    // The installer: a script runs `sysinstall` from an SD card (a GPT,
    // a FAT boot partition the runner builds) onto an NVMe drive that
    // has another system's table on it. The runner then reads the
    // drive (table, copy, command line, blanked system partition) and
    // boots from it alone, under the fs drill.
    .{
        .name = "install",
        .kind = .install,
        .pass = "install-test: PASS",
        .extra = "install: done; the system partition is",
        .always_extra = "install: refused: not confirmed",
        .extra2 = "sysinstall: done: boot partition copied",
        .append = "profile=install",
        .timeout_s = 180,
    },
    // An update: a script puts a manifest and a new kernel image in a
    // directory of the system volume and has the update service apply
    // them to the boot partition the system started from, after three
    // manifests it must refuse. The runner then reads that partition.
    .{
        .name = "update",
        .kind = .update,
        .pass = "update-test: PASS",
        .extra = "update: moss drill-5 is on the boot partition, read back and checked; restart to run it",
        .always_extra = "update: refused: the update is older than the system that is running",
        .extra2 = "update: no update server is set; set one with: update-server http://HOST:PORT",
        .extra3 = "update: check: moss dev is running; drill-5 is available",
        // The boot's flags: this boot says `once`, and the partition's
        // cmdline.txt holds a one-boot line (update_cmdline_once), so
        // init starts the update service to put the standing flags
        // back; the script then sets others, and the runner reads the
        // file.
        .extra4 = "update: flags: standing debug=net, next debug=all",
        .append = "profile=update unattended once root=" ++ sysvol_root,
        .timeout_s = 180,
    },
    // A signed update: the same system with an update service that
    // holds the drill's key. The server's manifest is signed by it; the
    // script offers the service that manifest altered, unsigned, with a
    // signature that is not one and with a stranger's, then an older
    // manifest truly signed and another image under the signed
    // manifest, and at last takes the update. The runner signs what
    // the server holds, and reads the boot partition afterwards.
    .{
        .name = "updkey",
        .kind = .update,
        .pass = "updkey-test: PASS",
        .extra = "updkey: moss drill-7 is on the boot partition, read back and checked; restart to run it",
        .always_extra = "updkey: refused an altered manifest: the update is not signed by this system's update key; nothing of it was read",
        .extra2 = "sysupdate: drill-7 (signed) is on the boot partition",
        .extra3 = "updkey: refused an older update with a true signature: the update is older than the system that is running",
        .append = "profile=updkey unattended root=" ++ sysvol_root,
        .timeout_s = 180,
    },
    .{
        .name = "fs",
        .kind = .blk,
        .pass = "fs-test: PASS",
        .extra = "formatted fresh mossfs (std hierarchy, encrypted)",
        .always_extra = "alice: v2 ops verified",
        .second_run_extra = "existing mossfs found (encrypted, key verified)",
        .append = "profile=fs",
    },
    .{ .name = "net", .kind = .net, .pass = "net-test: PASS", .extra = "mshrun: script: served 107", .always_extra = "echocli: handed-off socket echoed on a new view", .append = "profile=net" },
    .{ .name = "dot", .kind = .dot, .pass = "dot-test: PASS", .extra = "mshrun: script: dot resolve ok", .append = "profile=dot" },
    .{ .name = "jsrun", .kind = .web, .pass = "jsrun-test: PASS", .extra = "mshrun: script: jsrun ok", .always_extra = "mshrun: script: js-run value ok", .append = "profile=jsrun" },
    .{ .name = "acid3", .kind = .web, .pass = "acid3-test: PASS", .extra = "mshrun: script: acid3 done", .append = "profile=acid3", .timeout_s = 150 },
    .{ .name = "web", .kind = .web, .pass = "web-test: PASS", .extra = "mshrun: script: web fixtures ok", .append = "profile=web" },
    .{ .name = "browser", .kind = .browser, .pass = "browser-test: PASS", .extra = "browser: closed tabs=1", .always_extra = "page t1: load done", .extra2 = "topbar: exit note=logging out", .append = "profile=browser", .timeout_s = 450 },
    // The address bar, its suggestions, Settings and the known-bad
    // warning: the browser's kernel and profile, a drive of its own.
    .{ .name = "webbar", .kind = .webbar, .pass = "browser-test: PASS", .extra = "browser: closed tabs=1", .always_extra = "browser: search Fixture for moss rocks", .extra2 = "topbar: exit note=logging out", .append = "profile=browser", .timeout_s = 450 },
    .{ .name = "webfab", .kind = .webfab, .pass = "webfab-test: PASS", .extra = "browser: closed tabs=1", .always_extra = "page t1: hosted on node 2", .extra2 = "topbar: exit note=logging out", .append = "profile=webfab", .timeout_s = 240 },
    .{ .name = "webexit", .kind = .webexit, .pass = "webexit-test: PASS", .extra = "browser: closed tabs=1", .always_extra = "page t1: fetching through node 2", .extra2 = "topbar: exit note=logging out", .append = "profile=webfab", .timeout_s = 240 },
    .{ .name = "webpage", .kind = .web, .pass = "webpage-test: PASS", .extra = "webpagecli: page domains ok", .extra2 = "webpagecli: the page that read past its arena died, as it should", .extra3 = "webpage: reclaimed ", .extra4 = "webpage: click on <button #langs>", .extra5 = "webpage: animation ran ", .extra6 = "webhost: face IBMPlexSansHebrew-Regular.ttf read for the pages", .extra7 = "webhost: face IBMPlexSansKR-Regular.ttf read for the pages", .extra8 = "webhost: face NotoSansMyanmar-Regular.ttf read for the pages", .extra9 = "webhost: face IBMPlexSansArabic-Regular.ttf read for the pages", .absent = "characters had no glyph", .append = "profile=webpage", .timeout_s = 200 },
    .{
        .name = "users",
        .kind = .blk,
        .pass = "users-test: PASS",
        .extra = "users-drill: homes isolated",
        .always_extra = "the home persisted across sessions",
        .append = "profile=users",
    },
    .{
        .name = "login",
        .kind = .login,
        .pass = "login-test: PASS",
        .extra = "usersvc: 1 open home committed before the power went",
        .always_extra = "homefs: grown from 16 MB to 24 MB",
        .extra2 = "usersvc: a new user: carol",
        .extra3 = "usersvc: removed, with their home: carol",
        .append = "profile=login",
        .timeout_s = 120,
    },
    .{ .name = "rng", .pass = "rng-test: PASS", .extra = "rngprobe: unseeded pool refuses getrandom" },
    .{
        .name = "flogin",
        .kind = .flogin,
        .pass = "flogin-test: PASS",
        .extra = "fetched from node 1",
        .always_extra = "mshrun: script: remote stages done",
        .timeout_s = 150,
    },
    .{
        .name = "shell",
        .kind = .shell,
        .pass = "shell-test: PASS",
        .extra = "fabric identity born and certified",
        .always_extra = "mshrun: hello from a script: ",
        .second_run_extra = "fabric identity restored from state",
        .timeout_s = 120,
    },
    .{ .name = "serial", .kind = .serial, .pass = "serial-test: PASS", .extra = "uart: PL011 console up", .always_extra = "as a device is refused", .append = "profile=serial", .timeout_s = 120 },
    .{ .name = "fabric", .kind = .cluster, .pass = "fabric-test: PASS", .extra = "fabsvc: revoked identity refused", .timeout_s = 150 },
};

const check_dir = "zig-out/check";
/// The display drills' GPU: the boot-time scanout the desktop starts on,
/// which QEMU's EDID gives as the monitor's native mode (gpusvc boots at
/// it): 1280×1024, or 1920×1080 on a `+1x` row (`onex`).
const gpu_device_std = "virtio-gpu-pci,id=moss-gpu,disable-legacy=on,iommu_platform=on,xres=1280,yres=1024";
const gpu_device_1x = "virtio-gpu-pci,id=moss-gpu,disable-legacy=on,iommu_platform=on,xres=1920,yres=1080";

/// This worker's row is a `+1x` one: the Raspberry Pi 5's desktop, at
/// 1.0× text scale (the archive's home skeleton, build.zig) on a
/// 1920×1080 monitor. Set with `slot`, before the row runs; the screen
/// size below follows it.
threadlocal var onex: bool = false;

/// The row's suffix (`+1x`, `+6g`, ...; "" for a plain row): a drill's
/// screenshots are named for its row, since a row and its suffixed
/// twin run at the same time and would otherwise write, and read back,
/// each other's pictures (`zig-out/check/editor-picker+1x.ppm`).
threadlocal var row_suffix: []const u8 = "";

/// A screenshot's path for this row: `X.ppm` as `X<suffix>.ppm`.
fn shotPath(path: []const u8) []const u8 {
    if (row_suffix.len == 0 or !std.mem.endsWith(u8, path, ".ppm")) return path;
    // Named for the row already (`<spec.name>.ppm`).
    if (std.mem.endsWith(u8, path[0 .. path.len - 4], row_suffix)) return path;
    return std.fmt.allocPrint(gpa, "{s}{s}.ppm", .{ path[0 .. path.len - 4], row_suffix }) catch path;
}

fn gpuDevice() []const u8 {
    return if (onex) gpu_device_1x else gpu_device_std;
}

/// The scanout the row's desktop boots at (the monitor's native mode):
/// what a drill clicks in, and what it expects a maximized window and a
/// screenshot to span. A drill that changes the output (`display`)
/// tracks the new size itself, from here.
fn screenW() u32 {
    return if (onex) 1920 else 1280;
}
fn screenH() u32 {
    return if (onex) 1080 else 1024;
}

/// The session's text scale as fontsvc says it in its `reconfigured`
/// line once the top bar has pushed the user's saved layer: the home
/// skeleton's 1.5, or 1.0 on a `+1x` row.
fn sessionFontLine() []const u8 {
    return if (onex) "fontsvc: reconfigured (ui 16px, scale 1.00)" else "fontsvc: reconfigured (ui 24px, scale 1.50)";
}
/// The launcher lists every `app:` unit of the session template
/// (boot/conf/sessiongui): five today. A new app changes this once.
/// The launcher's ready line, without its catalog size: adding an app is
/// not a change to every drill that opens the launcher.
const launcher_ready_line = "launcher: ready count=";

// Host TCP ports. Drills run concurrently (`--jobs`, one worker thread
// per QEMU), so every host port is per worker slot: slot 0 keeps the
// historical numbers below, slot s adds s*port_span. A worker sets `slot`
// once, before it runs anything; everything a drill binds or dials on the
// host goes through these.
threadlocal var slot: u16 = 0;
/// Where this process's slots begin: 0, or what `--copies` gave a copy
/// so that its ports are not another copy's.
var slot_base: u16 = 0;
const port_base: u16 = 31900;
const port_span: u16 = 20;
/// Where the slots of a copy or a lane have their ports. The first
/// eight slots end at 32060, and the system hands out 32768 and up to
/// outgoing connections: a lane whose ports were simply further along
/// had one taken from under it by another drill's connection, and its
/// first node never started.
const far_port_base: u16 = 20000;
fn hostPort(offset: u16) u16 {
    if (slot < max_jobs) return port_base + slot * port_span + offset;
    return far_port_base + (slot - max_jobs) * port_span + offset;
}
fn clusterPort() u16 {
    return hostPort(1);
}
fn clusterPort2() u16 {
    return hostPort(2);
}
/// The imposter's hub port.
fn clusterPort3() u16 {
    return hostPort(4);
}
fn shellPort() u16 {
    return hostPort(3);
}
/// The net check's port forward to the script's HTTP server (:8080).
fn httpPort() u16 {
    return hostPort(9);
}
/// Where the host reaches the moss server's own TLS listener (`serve`
/// over a tls-listener), forwarded to the guest's :8443.
fn tlsSrvPort() u16 {
    return hostPort(11);
}
// Two host ports are dialed BY THE GUEST (as 10.0.2.2, slirp's name for
// the host), so the guest's own config names them and they cannot move
// with the slot: the net drill's TLS server (`openssl s_server -www` with
// the tls.moss.test certificate under lib/tls/; boot/scripts/net-drill.msh
// dials :31910) and the locale updater's fixture server (`openssl -WWW`;
// boot/conf/locale.msh dials :31912). Drills that bind them hold
// `guest_ports_lock` for their whole run instead — two short drills, so
// serializing them costs the gate nothing measurable.
const guest_tls_port: u16 = 31910;
const guest_locale_port: u16 = 31912;
var guest_ports_lock: Io.Mutex = .init;
/// The same between two runs started separately (`--lane`): a
/// directory that one of them has made. It is under `zig-out/bin`,
/// which every lane's own directory links to, so it is one place. One
/// left by a run that was killed is taken over after a quarter hour.
fn guestPortsHeld(take: bool) void {
    const cmd = if (take)
        "d=zig-out/bin/.guest-ports; until mkdir \"$d\" 2>/dev/null; do find \"$d\" -maxdepth 0 -mmin +15 -exec rmdir {} \\; 2>/dev/null; sleep 0.2; done"
    else
        "rmdir zig-out/bin/.guest-ports 2>/dev/null";
    var child = std.process.spawn(io, .{ .argv = &.{ "sh", "-c", cmd }, .stdin = .ignore }) catch return;
    _ = child.wait(io) catch {};
}
/// The fabric-login drill's own hub port: a listener the three-node
/// drill left in TIME_WAIT must never be the one node 2 dials.
fn floginPort() u16 {
    return hostPort(14);
}
const poll_ms = 100;

var io: Io = undefined;
// Every worker allocates through this and nothing is ever freed (the
// process is the arena): thread-safe, so the workers need no coordination.
var gpa: std.mem.Allocator = undefined;
const cwd = Io.Dir.cwd();

var keep_disk = false;

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    gpa = std.heap.smp_allocator;
    keep_disk = init.environ_map.get("MOSS_KEEP_DISK") != null;

    var argv_list: std.ArrayList([]const u8) = .empty;
    var arg_it = std.process.Args.Iterator.init(init.minimal.args);
    while (arg_it.next()) |a| try argv_list.append(gpa, try gpa.dupe(u8, a));
    const argv = argv_list.items;
    var repeat: u32 = 1;
    var only: ?[]const u8 = null;
    var jobs_n: u16 = defaultJobs();
    var copies: u16 = 1;
    var lane: u16 = 0;
    var i: usize = 1;
    while (i < argv.len and std.mem.startsWith(u8, argv[i], "--")) {
        if (i + 1 >= argv.len) break;
        if (std.mem.eql(u8, argv[i], "--repeat")) {
            repeat = std.fmt.parseInt(u32, argv[i + 1], 10) catch 0;
        } else if (std.mem.eql(u8, argv[i], "--jobs")) {
            jobs_n = std.fmt.parseInt(u16, argv[i + 1], 10) catch 0;
        } else if (std.mem.eql(u8, argv[i], "--copies")) {
            copies = std.fmt.parseInt(u16, argv[i + 1], 10) catch 0;
        } else if (std.mem.eql(u8, argv[i], "--lane")) {
            lane = std.fmt.parseInt(u16, argv[i + 1], 10) catch 0;
        } else if (std.mem.eql(u8, argv[i], "--slot-base")) {
            slot_base = std.fmt.parseInt(u16, argv[i + 1], 10) catch 0;
        } else if (std.mem.eql(u8, argv[i], "--only")) {
            only = argv[i + 1];
        } else if (std.mem.eql(u8, argv[i], "--arch")) {
            target_arch = std.meta.stringToEnum(Arch, argv[i + 1]) orelse {
                std.debug.print("runner: unknown --arch {s}\n", .{argv[i + 1]});
                return 2;
            };
        } else if (std.mem.eql(u8, argv[i], "--tcg")) {
            force_tcg = true;
            i += 1;
            continue;
        } else if (std.mem.eql(u8, argv[i], "--require-kvm")) {
            require_kvm = true;
            i += 1;
            continue;
        } else if (std.mem.eql(u8, argv[i], "--hvf")) {
            force_hvf = true;
            i += 1;
            continue;
        } else if (std.mem.eql(u8, argv[i], "--limine")) {
            limine_dir = argv[i + 1];
        } else if (std.mem.eql(u8, argv[i], "--ovmf")) {
            ovmf_code = argv[i + 1];
        } else if (std.mem.eql(u8, argv[i], "--ovmf-vars")) {
            ovmf_vars = argv[i + 1];
        } else break;
        i += 2;
    }
    if (copies > 1 or lane > 0) return runCopies(argv, copies, lane);
    if ((require_kvm and (target_arch != .x86_64 or force_tcg)) or repeat == 0 or jobs_n == 0 or copies == 0 or argv.len - i < 2 or (argv.len - i) % 2 != 0) {
        std.debug.print("usage: runner [--repeat N] [--jobs N] [--copies N] [--lane N] [--only a,b] [--arch aarch64|x86_64] [--tcg | --require-kvm] [--limine DIR] [--ovmf FD] [--ovmf-vars FD] <name> <kernel> ...\n", .{});
        return 2;
    }
    cwd.createDirPath(io, check_dir) catch {};

    var failures: u32 = 0;
    var jobs: std.ArrayList(Job) = .empty;
    while (i + 1 < argv.len) : (i += 2) {
        const label = argv[i];
        const bin = argv[i + 1];
        const base = @import("check_filter.zig").baseName(label);
        if (!@import("check_filter.zig").selected(only, label)) continue;
        var spec = specByName(base) orelse {
            std.debug.print("[FAIL] {s}: no spec for this test\n", .{label});
            failures += 1;
            continue;
        };
        spec.name = label; // logs and disks per label: the +rs pass keeps its own
        if (target_arch == .x86_64) {
            if (spec.pass_x86) |p| spec.pass = p;
            if (spec.extra_x86) |e| spec.extra = e;
        }
        try jobs.append(gpa, .{ .spec = spec, .bin = bin, .repeat = repeat });
    }
    // Longest first, so the tail of the run is short drills filling in
    // behind the long ones, not one long drill running alone. A spec's
    // timeout is the only duration hint there is; the sort is stable so
    // ties keep the build's order.
    sortLongestFirst(jobs.items);

    const started = Io.Clock.awake.now(io);
    const workers: u16 = @intCast(@min(jobs_n, @max(jobs.items.len, 1)));
    // Two runs on one machine share ports unless one has a lane of its
    // own: the second is refused here, before it starts a QEMU that
    // would fail to bind or a QMP client that would reach the first
    // run's machine (2026-12-12: such a pair hung for an hour and a half).
    for (0..workers) |w| {
        slot = slot_base + @as(u16, @intCast(w));
        if (slotPortsBusy()) |port| {
            std.debug.print("runner: port {d} is already in use: is another check running on this machine? Give one of them a lane of its own (-Dlane=N); `ss -ltnp` names who holds the port\n", .{port});
            return 2;
        }
    }
    slot = 0;
    var pool: Pool = .{ .jobs = jobs.items };
    var threads: [max_jobs]?std.Thread = @splat(null);
    for (0..workers) |w| {
        threads[w] = std.Thread.spawn(.{}, Pool.worker, .{ &pool, @as(u16, @intCast(w)) }) catch |e| blk: {
            std.debug.print("runner: could not start worker {d}: {t}\n", .{ w, e });
            break :blk null;
        };
    }
    for (threads[0..workers]) |t| if (t) |th| th.join();
    if (pool.next.load(.monotonic) < jobs.items.len) {
        // A worker failed to start and no thread ran; run what is left here.
        pool.worker(0);
    }
    const wall = started.durationTo(Io.Clock.awake.now(io)).toMilliseconds();

    var total_polls: u64 = 0;
    for (jobs.items) |j| {
        total_polls += j.polls;
        if (!j.ok) failures += 1;
    }
    const ran = jobs.items.len;
    if (failures == 0) {
        if (workers > 1) {
            std.debug.print("check: all {d} OS tests passed ({d}s wall, {d}s of drills, {d} at a time)\n", .{ ran, @divTrunc(wall, 1000), total_polls / 10, workers });
        } else {
            std.debug.print("check: all {d} OS tests passed ({d}s)\n", .{ ran, total_polls / 10 });
        }
        return 0;
    }
    std.debug.print("check: {d} of {d} FAILED\n", .{ failures, ran });
    return 1;
}

/// `--copies N`: the whole run, N times over at once. A soak ran its
/// repeats one after another because every run of a drill writes the
/// same files (its log, its disk, its screenshots) and binds the same
/// ports, so sixty tries at a failure that shows one time in ten were
/// sixty runs in a row, forty minutes. Each copy is this program again
/// in a directory of its own (`zig-out/soak/K`, which holds links to
/// everything here but `zig-out/check`, so every path a drill is given
/// or writes means the same thing there) with slots of its own for
/// its ports. `--copies 8 --repeat 8` is sixty-four runs in the time
/// of eight. Not for the two drills whose guests dial a fixed host
/// port (`net`, `locale`): their copies would bind the same one.
///
/// `--lane N` is one such copy, in `zig-out/soak/laneN`, for a second
/// run beside another that was started on its own: the x86_64 gate
/// while the aarch64 one runs. The two drills with a fixed port wait
/// for it across lanes (`guestPortsHeld`).
fn runCopies(argv: []const []const u8, copies: u16, lane: u16) !u8 {
    const farm =
        \\set -e
        \\d="zig-out/soak/$1"; shift
        \\root=$(pwd)
        \\rm -rf "$d"; mkdir -p "$d/zig-out/check"
        \\for e in "$root"/* "$root"/.zig-cache; do
        \\  b=$(basename "$e"); [ "$b" = zig-out ] || ln -s "$e" "$d/$b"
        \\done
        \\for e in "$root"/zig-out/*; do
        \\  b=$(basename "$e"); [ "$b" = check ] || [ "$b" = soak ] || ln -s "$e" "$d/zig-out/$b"
        \\done
        \\cd "$d"; exec "$@"
    ;
    // A lane's copies (`--lane N --copies K`) are copies of their own:
    // until 2026-12-12 every one of them was handed `laneN` and the
    // lane's slots, and they raced each other's `rm -rf` and `ln` and
    // ports, so one ran and the run failed. Copy 0 keeps the lane's
    // slots (block 16 + N); copy k > 0 has block 33 + 5(N - 1) + k - 1,
    // past every lane's first (17..32) and plain copies' (0..15), up to
    // six copies for each of lanes 1 to 9: the far ports end at 32767,
    // which is block 79.
    if (lane > 0 and copies > 1 and (copies > 6 or lane > 9)) {
        std.debug.print("runner: a lane runs at most 6 copies, and only lanes 1 to 9 have room for more than one (the ports would pass 32767)\n", .{});
        return 1;
    }
    const started = Io.Clock.awake.now(io);
    const kids = try gpa.alloc(?std.process.Child, copies);
    for (kids, 0..) |*kid, k| {
        var args: std.ArrayList([]const u8) = .empty;
        const dir = if (lane > 0 and k == 0) try std.fmt.allocPrint(gpa, "lane{d}", .{lane}) else if (lane > 0) try std.fmt.allocPrint(gpa, "lane{d}-{d}", .{ lane, k }) else try std.fmt.allocPrint(gpa, "{d}", .{k});
        const base = if (lane > 0 and k == 0) (16 + lane) * max_jobs else if (lane > 0) (33 + 5 * (lane - 1) + @as(u16, @intCast(k)) - 1) * max_jobs else @as(u16, @intCast(k)) * max_jobs;
        try args.appendSlice(gpa, &.{ "sh", "-c", farm, "sh", dir, argv[0] });
        try args.appendSlice(gpa, &.{ "--slot-base", try std.fmt.allocPrint(gpa, "{d}", .{base}) });
        var a: usize = 1;
        while (a < argv.len) : (a += 1) {
            if (std.mem.eql(u8, argv[a], "--copies") or std.mem.eql(u8, argv[a], "--lane")) {
                a += 1;
                continue;
            }
            try args.append(gpa, argv[a]);
        }
        kid.* = std.process.spawn(io, .{ .argv = args.items, .stdin = .ignore }) catch |e| blk: {
            std.debug.print("runner: could not start copy {d}: {t}\n", .{ k, e });
            break :blk null;
        };
    }
    var failed: u16 = 0;
    for (kids, 0..) |*kid, k| {
        const ok = if (kid.*) |*c| blk: {
            const term = c.wait(io) catch break :blk false;
            break :blk term == .exited and term.exited == 0;
        } else false;
        if (!ok) {
            failed += 1;
            if (lane == 0) {
                std.debug.print("copies: copy {d} FAILED (its logs: zig-out/soak/{d}/zig-out/check)\n", .{ k, k });
            } else if (k == 0) {
                std.debug.print("lane {d}: its logs are in zig-out/soak/lane{d}/zig-out/check\n", .{ lane, lane });
            } else {
                std.debug.print("lane {d}: copy {d} FAILED (its logs: zig-out/soak/lane{d}-{d}/zig-out/check)\n", .{ lane, k, lane, k });
            }
        }
    }
    const wall = started.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    if (lane > 0) return @intFromBool(failed != 0);
    if (failed == 0) {
        std.debug.print("copies: all {d} passed ({d}s wall)\n", .{ copies, @divTrunc(wall, 1000) });
        return 0;
    }
    std.debug.print("copies: {d} of {d} FAILED ({d}s wall)\n", .{ failed, copies, @divTrunc(wall, 1000) });
    return 1;
}

/// One drill to run: its spec (name already labelled), kernel image, and
/// the result once a worker has run it `repeat` times.
const Job = struct {
    spec: Spec,
    bin: []const u8,
    repeat: u32,
    ok: bool = false,
    polls: u64 = 0,
};

/// How many drills run at once: a QEMU is 4 vCPUs of TCG, so a quarter of
/// the host's cores, at least one, at most `max_jobs`. `--jobs 1` is the
/// sequential mode for flake hunts, where contention must not be a factor.
const max_jobs = 8;
/// Half of the cores that are idle as the run starts, between 3 and
/// `max_jobs`. A quarter of the cores, at most 4, until 2026-12-15: the
/// drills mostly wait (boots, sleeps, timeouts), and on the 16-thread
/// dev machine both architectures' gates side by side took 505 s at 4
/// each and 301, 293 and 289 s at 8 each, all green, with nothing else
/// running. With other builds beside them (load 15 to 20) three gates
/// at 8 each lost one drill apiece to its clock, a different one each
/// time (dot, editor, nodevm), so the count gives way to the load: the
/// greater of the one- and five-minute averages from /proc/loadavg
/// counts as cores taken. Half,
/// because a gate is two runs at once and each reads the same load.
fn defaultJobs() u16 {
    const cpus: f64 = @floatFromInt(std.Thread.getCpuCount() catch 4);
    const idle = @max(cpus - hostLoad(), 0);
    return @intFromFloat(@min(@max(@floor(idle / 2), 3), @as(f64, max_jobs)));
}

/// The host's one-minute load average, 0 where it cannot be read.
fn hostLoad() f64 {
    // By `readGrowing`: /proc files say they are 0 bytes long, and std's
    // whole-file read believed it (the load read as 0, and every run took
    // eight).
    const text = readGrowing("/proc/loadavg", 256) orelse return 0;
    // The greater of the one- and five-minute averages: builds beside a
    // gate come in bursts, and a gate that started in a lull took eight
    // (2026-12-15: load 7 then, 20 over the five minutes before).
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    const one = std.fmt.parseFloat(f64, it.next() orelse return 0) catch 0;
    const five = std.fmt.parseFloat(f64, it.next() orelse return one) catch 0;
    return @max(one, five);
}

/// The worker pool: threads take the next job from a shared cursor; each
/// thread is one port slot, so its QEMU and host servers never collide
/// with another worker's. Results land in the jobs; the summary reads
/// them once every thread has joined.
const Pool = struct {
    jobs: []Job,
    next: std.atomic.Value(usize) = .init(0),

    fn worker(p: *Pool, index: u16) void {
        slot = slot_base + index;
        while (true) {
            const n = p.next.fetchAdd(1, .monotonic);
            if (n >= p.jobs.len) return;
            runJob(&p.jobs[n]);
        }
    }
};

fn runJob(j: *Job) void {
    const label = j.spec.name;
    onex = std.mem.endsWith(u8, label, "+1x");
    row_suffix = label[@import("check_filter.zig").baseName(label).len..];
    scanout_w = screenW();
    scanout_h = screenH();
    // HVF has no nested virtualization: the hypervisor drills are not
    // for this mode, and say so rather than fail at EL1.
    if (force_hvf) for ([_][]const u8{ "vm", "guest", "vmnode", "nodevm" }) |el2| if (std.mem.eql(u8, label, el2)) {
        std.debug.print("[skip] {s:<10} needs EL2 (no nested virtualization under HVF)\n", .{label});
        j.ok = true;
        return;
    };
    if (force_hvf and std.mem.eql(u8, label, "pan")) {
        // HVF reports PAN in the ID registers and then lets the access
        // through (2026-10-09); the drill's verdict is about the CPU, not us.
        std.debug.print("[skip] {s:<10} PAN is not enforced under HVF\n", .{label});
        j.ok = true;
        return;
    }
    const guest_dialed = j.spec.kind == .net or j.spec.kind == .localeupd;
    if (guest_dialed) guest_ports_lock.lockUncancelable(io);
    defer if (guest_dialed) guest_ports_lock.unlock(io);
    if (guest_dialed) guestPortsHeld(true);
    defer if (guest_dialed) guestPortsHeld(false);
    var ok = true;
    var runs: u32 = 0;
    while (ok and runs < j.repeat) : (runs += 1) {
        machinesReset(label);
        // Another run's QEMU on one of this slot's ports would answer
        // this drill's QMP, and this drill's own QEMU would exit unable
        // to bind it: said plainly, not waited on.
        if (slotPortsBusy()) |port| {
            std.debug.print("[FAIL] {s}: port {d} of this drill's slot is already in use, before its QEMU started: another check run on this machine without -Dlane? (`ss -ltnp` names who holds it)\n", .{ label, port });
            ok = false;
            break;
        }
        ok = runSpec(j.spec, j.bin, &j.polls) catch |e| blk: {
            std.debug.print("[FAIL] {s}: runner error {t}\n", .{ label, e });
            break :blk false;
        };
    }
    j.ok = ok;
    if (ok) {
        if (j.repeat > 1) {
            std.debug.print("[ ok ] {s:<10} {d}.{d}s  x{d}\n", .{ label, j.polls / 10, j.polls % 10, j.repeat });
        } else {
            std.debug.print("[ ok ] {s:<10} {d}.{d}s\n", .{ label, j.polls / 10, j.polls % 10 });
        }
    } else {
        if (runs > 1) std.debug.print("[FAIL] {s}: failed on run {d} of {d}\n", .{ label, runs, j.repeat });
        // Keep the evidence: the next run of this label would overwrite
        // its log, and a failure that took ten runs to show is not
        // worth losing to an eager rerun.
        keepFailedLog(label);
    }
}

fn sortLongestFirst(jobs: []Job) void {
    // Insertion sort: stable, and the list is short.
    var i: usize = 1;
    while (i < jobs.len) : (i += 1) {
        var k = i;
        while (k > 0 and jobs[k - 1].spec.timeout_s < jobs[k].spec.timeout_s) : (k -= 1) {
            std.mem.swap(Job, &jobs[k - 1], &jobs[k]);
        }
    }
}

/// Copy `<label>-1.log` to `<label>-failed.log` (overwriting an older
/// keepsake), so a rerun cannot erase the failing run's serial log.
fn keepFailedLog(label: []const u8) void {
    const src = std.fmt.allocPrint(gpa, "{s}/{s}-1.log", .{ check_dir, label }) catch return;
    const dst = std.fmt.allocPrint(gpa, "{s}/{s}-failed.log", .{ check_dir, label }) catch return;
    cwd.copyFile(src, cwd, dst, io, .{}) catch return;
    std.debug.print("       (log kept as {s})\n", .{dst});
}

fn specByName(name: []const u8) ?Spec {
    for (specs) |s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

fn runSpec(spec: Spec, bin: []const u8, polls: *u64) !bool {
    if (spec.kind == .cluster) return runCluster(spec, bin, polls);
    if (spec.kind == .shell) return runShell(spec, bin, polls);
    if (spec.kind == .serial) return runSerial(spec, bin, polls);
    if (spec.kind == .install) return runInstall(spec, bin, polls);
    if (spec.kind == .update or spec.kind == .updgui) return runUpdate(spec, bin, polls);
    if (spec.kind == .trial) return runTrial(spec, bin, polls);
    if (spec.kind == .flipstand) return runFlipStand(spec, bin, polls);
    if (spec.kind == .fliplate) return runFlipLate(spec, bin, polls);
    if (spec.kind == .login) return runLogin(spec, bin, polls);
    if (spec.kind == .flogin) return runFlogin(spec, bin, polls);
    if (spec.kind == .fabgui) return runFabGui(spec, bin, polls);
    if (spec.kind == .netbrowse) return runNetBrowse(spec, bin, polls);
    if (spec.kind == .webfab) return runWebFab(spec, bin, polls);
    if (spec.kind == .webexit) return runWebExit(spec, bin, polls);
    if (spec.kind == .nodes) return runNodes(spec, bin, polls);
    if (spec.kind == .fabsignal) return runFabSignal(spec, bin, polls);
    if (spec.kind == .browse) return runBrowse(spec, bin, polls);
    if (spec.kind == .noticefab) return runNoticeFab(spec, bin, polls);

    const disk = try std.fmt.allocPrint(gpa, "{s}/{s}.img", .{ check_dir, spec.name });
    if (spec.kind == .blk or spec.kind == .net or spec.kind == .netconf or spec.kind == .dot or spec.kind == .web or spec.kind == .localeupd or spec.kind == .restricted or spec.kind == .gseat or spec.kind == .gsession or spec.kind == .firstboot or spec.kind == .lconsole or spec.kind == .gisession or spec.kind == .gboom or spec.kind == .guishell or spec.kind == .guishellro or spec.kind == .display or spec.kind == .largetext or spec.kind == .power or spec.kind == .restart or spec.kind == .topbar or spec.kind == .explorer or spec.kind == .help or spec.kind == .terminal or spec.kind == .keys or spec.kind == .editor or spec.kind == .nodevm or spec.kind == .browser or spec.kind == .webbar or spec.kind == .keptring or spec.kind == .notices or spec.kind == .noticeprefs or spec.kind == .noticehub or spec.kind == .noticetime or spec.kind == .gfx or spec.kind == .flipfake) try makeDisk(disk);

    if (spec.kind == .sysvol or spec.kind == .passform) try makeSysvolDisk(disk);

    if (!try runOnce(spec, bin, disk, 1, spec.extra, polls)) return false;
    if (spec.warm) return true; // its second run was the same machine's
    if (spec.second_run_extra) |extra2| {
        return runOnce(spec, bin, disk, 2, extra2, polls);
    }
    return true;
}

fn runOnce(spec: Spec, bin: []const u8, disk: []const u8, run_no: u32, extra: ?[]const u8, polls: *u64) !bool {
    const log_path = try std.fmt.allocPrint(gpa, "{s}/{s}-{d}.log", .{ check_dir, spec.name, run_no });
    cwd.deleteFile(io, log_path) catch {};

    var args: std.ArrayList([]const u8) = .empty;
    try appendBase(&args, log_path, bin, spec.name, spec.append);
    switch (spec.kind) {
        .sysvol => try appendDisk(&args, disk),
        // The disk, and a network whose 10.0.2.100:9002 is the update
        // server: a script the runner writes, started once a request.
        .update, .updgui => {
            if (spec.kind == .updgui) try args.appendSlice(gpa, &.{
                "-device", gpuDevice(),
                "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
                "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
                "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
            });
            try appendDisk(&args, disk);
            try args.appendSlice(gpa, &.{
                "-netdev",
                try std.fmt.allocPrint(gpa, "user,id=n0,guestfwd=tcp:10.0.2.100:9002-cmd:sh {s}/{s}-serve.sh {s}/{s}-server", .{ check_dir, spec.name, check_dir, spec.name }),
                "-device",
                "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
            });
        },
        // Run 1: the card to install from and the drive to install to.
        // Run 2: the drive alone.
        .install => {
            if (run_no == 1) try args.appendSlice(gpa, &.{
                "-drive",  try std.fmt.allocPrint(gpa, "if=none,file={s}.sd,format=raw,id=sdcard", .{disk}),
                "-device", "sdhci-pci",
                "-device", "sd-card,drive=sdcard",
            });
            try args.appendSlice(gpa, &.{
                "-drive",  try std.fmt.allocPrint(gpa, "if=none,file={s},format=raw,id=nvme0", .{disk}),
                "-device", "nvme,serial=moss-check,drive=nvme0",
            });
        },
        .blk => {
            try appendDisk(&args, disk);
            // An SD card behind a standard host controller, for the
            // card driver's half of the blk row. 4 GB (sparse): QEMU
            // makes a card over 2 GB the high-capacity kind, the only
            // kind the driver reads, and wants a power of two.
            const card = try std.fmt.allocPrint(gpa, "{s}.sd", .{disk});
            {
                const f = try cwd.createFile(io, card, .{ .truncate = true });
                defer f.close(io);
                try f.setLength(io, 4 << 30);
            }
            try args.appendSlice(gpa, &.{
                "-drive",  try std.fmt.allocPrint(gpa, "if=none,file={s},format=raw,id=sdcard", .{card}),
                "-device", "sdhci-pci",
                "-device", "sd-card,drive=sdcard",
            });
            // And an NVMe drive, for that driver's third of the row.
            const nvme = try std.fmt.allocPrint(gpa, "{s}.nvme", .{disk});
            {
                const f = try cwd.createFile(io, nvme, .{ .truncate = true });
                defer f.close(io);
                try f.setLength(io, 64 << 20);
            }
            try args.appendSlice(gpa, &.{
                "-drive",  try std.fmt.allocPrint(gpa, "if=none,file={s},format=raw,id=nvme0", .{nvme}),
                "-device", "nvme,serial=moss-check,drive=nvme0",
            });
        },
        // The wire echo (cat), a canned HTTP server for `fetch`, and a
        // forward from the host to the script's own server.
        .net => try args.appendSlice(gpa, &.{
            "-netdev",
            try std.fmt.allocPrint(gpa, "user,id=n0,guestfwd=tcp:10.0.2.100:9000-cmd:cat," ++
                "guestfwd=tcp:10.0.2.100:9001-cmd:printf 'HTTP/1.1 200 OK\\r\\nContent-Length: 11\\r\\n\\r\\nhello moss!'," ++
                "hostfwd=tcp:127.0.0.1:{d}-:8080," ++
                "hostfwd=tcp:127.0.0.1:{d}-:8443", .{ httpPort(), tlsSrvPort() }),
            "-device",
            "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
            "-object",
            "filter-dump,id=f0,netdev=n0,file=zig-out/check/net.pcap",
            // Entropy: a TLS handshake draws on the kernel pool, which rngd seeds.
            "-device",
            "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
        }),
        // The DNS-over-TLS drill: a NIC on slirp with a guestfwd to the
        // DoT responder (moss's own TLS server over stdio, one per
        // connection), and an entropy device for dotd's handshakes.
        .dot => try args.appendSlice(gpa, &.{
            "-netdev",
            "user,id=n0,guestfwd=tcp:10.0.2.100:853-cmd:zig-out/bin/dot-responder",
            "-device",
            "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
            "-device",
            "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
        }),
        // The web drill: the fixture servers and the script are all guests
        // on loopback, so a plain slirp NIC (for the device) and entropy for
        // the TLS handshakes; and the slow server, 200 ms an answer, one
        // process a connection (tools/delay-responder.zig), at
        // 10.0.2.100:9003.
        .web => try args.appendSlice(gpa, &.{
            "-netdev", "user,id=n0,guestfwd=tcp:10.0.2.100:9003-cmd:zig-out/bin/delay-responder",
            "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
            "-device", "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
        }),
        // The locale updater: a plain slirp NIC (the guest reaches the host
        // fixture server as 10.0.2.2) and an entropy device for the TLS
        // handshake.
        // The filtering resolver and the list service: a NIC on a
        // restricted user network (nothing routed past the host, so a
        // public resolver chosen in the drill is silent and nothing is
        // fetched from outside), entropy for TLS, and a disk for the
        // assets and the service's state.
        .restricted => try args.appendSlice(gpa, &.{
            "-netdev", "user,id=n0,restrict=on",
            "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
            "-device", "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
        }),
        .localeupd => try args.appendSlice(gpa, &.{
            "-netdev", "user,id=n0",
            "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
            "-device", "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
        }),
        // The guest-node drill from the desktop's Nodes app: the vmnode
        // devices plus a display, keyboard, tablet and QMP.
        .nodevm => {
            try appendDisk(&args, disk); // the fabric keeps its identity in state/
            try args.appendSlice(gpa, &.{
                "-netdev", "hubport,id=h1,hubid=0",
                "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
                "-netdev", "hubport,id=h2,hubid=0",
                "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h2",
                "-device", "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
                "-device", gpuDevice(),
                "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
                "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
                "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
            });
        },
        // Two NICs on one hub (host node 1, guest node 2) and a second
        // entropy device for the guest.
        .vmnode => try args.appendSlice(gpa, &.{
            "-netdev", "hubport,id=h1,hubid=0",
            "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
            "-netdev", "hubport,id=h2,hubid=0",
            "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h2",
            "-device", "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
        }),
        // The graphical drills: a virtio-gpu to draw on and a QMP port so
        // the host can screendump the scanout (the real-pixels half of the
        // "both" verification) and inject input.
        .gpu, .term, .comp => try args.appendSlice(gpa, &.{
            "-device",
            gpuDevice(),
            "-qmp",
            try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
        }),
        // The USB drill: a host controller with a keyboard on it, and a
        // QMP port to plug a second device in and out through.
        // The USB keyboard and mouse drill: both on a host controller,
        // and no other keyboard or pointer for QMP's events to go to.
        .usbhid => try args.appendSlice(gpa, &.{
            "-device",
            "qemu-xhci,id=xhci",
            "-device",
            "usb-kbd,bus=xhci.0",
            "-device",
            "usb-mouse,bus=xhci.0",
            "-qmp",
            try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
        }),
        .usb => try args.appendSlice(gpa, &.{
            "-device",
            "qemu-xhci,id=xhci",
            "-device",
            "usb-kbd,bus=xhci.0",
            "-qmp",
            try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
        }),
        // The input drill: a virtio keyboard and a QMP port to inject key
        // presses into it.
        .input => try args.appendSlice(gpa, &.{
            "-device",
            "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
            "-qmp",
            try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
        }),
        // The pointer drill: a keyboard (input index 0) then a tablet
        // (index 1, the absolute pointer inputsvc drives), plus QMP to move
        // the cursor and click.
        .ptr => try args.appendSlice(gpa, &.{
            "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
            "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
            "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
        }),
        // The compositor pointer drill and the mshl GUI click drill: a
        // display, keyboard + tablet, QMP.
        .pointer, .guiclick, .desktop, .alttab, .topbar, .dock, .listdemo, .cascade, .activity, .console => try args.appendSlice(gpa, &.{
            "-device", gpuDevice(),
            "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
            "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
            "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
        }),
        // The graphical seat / focus / trusted-path drill: both a display
        // to render on and a keyboard to type into, plus QMP to type and
        // screendump.
        .seat, .focus, .trust, .readers, .gui, .guilogin, .gtrust => try args.appendSlice(gpa, &.{
            "-device", gpuDevice(),
            "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
            "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
        }),
        // Two NICs on two user networks, an echo on each segment: the
        // interface-configuration drill.
        .netconf => {
            try args.appendSlice(gpa, &.{
                "-netdev", "user,id=n0,guestfwd=tcp:10.0.2.100:9000-cmd:cat",
                "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
                "-netdev", "user,id=n1,net=10.0.3.0/24,guestfwd=tcp:10.0.3.100:9000-cmd:cat",
                "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n1",
            });
            try appendDisk(&args, disk); // the persisted settings live on it
        },
        // The GUI session drills get one NIC on a user network, so the
        // system's network unit comes up and Settings has an interface to
        // show; nothing dials out.
        // The real-msh seat: the graphical devices plus a disk for mossfs
        // (the shell's filesystem view).
        // The GUI front door: the graphical devices, a disk for the users
        // volume, and QMP to type and screendump.
        // The kept-ring drill: a disk for the kept log, and QMP to reset
        // the machine the loop guard halted.
        .keptring => {
            try appendDisk(&args, disk);
            try args.appendSlice(gpa, &.{ "-qmp", try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}) });
        },
        .trial => try appendDisk(&args, disk),
        // The page-flip drill: a tablet too, for the pointer's plane.
        .flipfake, .flipstand, .fliplate => {
            try args.appendSlice(gpa, &.{
                "-device", gpuDevice(),
                "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
                "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
                "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
            });
            try appendDisk(&args, disk);
        },
        .gseat, .gsession, .firstboot, .passform, .lconsole, .gisession, .gboom => {
            try args.appendSlice(gpa, &.{
                "-device", gpuDevice(),
                "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
                "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
            });
            try appendDisk(&args, disk);
        },
        // The post-login GUI shell: like the front door, but the shell runs
        // on the pointer-capable compositor, so a tablet (input index 1,
        // after the keyboard) rides along for a working cursor.
        .guishell, .guishellro, .display, .largetext, .power, .restart, .explorer, .terminal, .keys, .editor, .browser, .webbar, .help, .notices, .noticeprefs, .noticehub, .noticetime, .gfx => {
            try args.appendSlice(gpa, &.{
                "-device", gpuDevice(),
                "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
                "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
                "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
            });
            // The NICs as run-gui boots them: two on a hub (the cluster
            // segment; the second is a guest node's, passed through by
            // vmnode) and one on QEMU's user network, leased — the Network
            // tab must list the two the cluster unit takes (a 96px list once
            // showed one and hid the other behind a scrollbar). And a second
            // entropy device, the guest's.
            // The browser drill: the fixture servers and the session's
            // broker share one network stack on loopback; a slirp NIC for
            // the device and entropy for the TLS handshakes.
            // The machine notice hub drill: a slirp NIC, so the network
            // service has a link and an address to say it is connected.
            if (spec.kind == .noticehub) try args.appendSlice(gpa, &.{
                "-netdev", "user,id=n0",
                "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
            });
            if (spec.kind == .browser or spec.kind == .webbar) try args.appendSlice(gpa, &.{
                "-netdev", "user,id=n0",
                "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
                "-device", "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
            });
            // The user network carries an echo server: the `netroute`
            // unit proves a connect leaves through the leased NIC and not
            // the hub (which once claimed every destination).
            if (spec.kind == .guishell or spec.kind == .guishellro) try args.appendSlice(gpa, &.{
                "-netdev", "hubport,id=h1,hubid=0",
                "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
                "-netdev", "hubport,id=h2,hubid=0",
                "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h2",
                "-netdev", "user,id=n2,guestfwd=tcp:10.0.2.100:9000-cmd:cat",
                "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n2",
                "-device", "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
            });
            try appendDisk(&args, disk);
        },
        else => {},
    }
    // Keep raw input and queue-overflow evidence alongside the GUI assertions.
    if (spec.kind == .gui) try args.appendSlice(gpa, &.{ "-D", "zig-out/check/gui-qmp-keys.log", "-trace", "enable=input_event_key_qcode", "-trace", "enable=virtio_input_queue_full" });
    // net and dot keep their assets (trust roots) in mossfs, so they
    // boot a scratch disk alongside the NIC.
    if (spec.kind == .net or spec.kind == .dot or spec.kind == .web or spec.kind == .localeupd or spec.kind == .restricted or spec.kind == .topbar) try appendDisk(&args, disk);

    var tls_server: ?std.process.Child = null;
    if (spec.kind == .net) tls_server = try spawnHelper(&.{
        "openssl", "s_server",                     "-accept", try std.fmt.allocPrint(gpa, "127.0.0.1:{d}", .{guest_tls_port}), "-www", "-tls1_3", "-quiet",
        "-cert",   "lib/tls/moss-test-server.pem", "-key",    "lib/tls/moss-test-server.key",
    });
    // The locale updater fetches its fixture blob over TLS: openssl in
    // file-serving mode (-WWW), the moss test cert, files relative to the
    // repo root (so GET /tools/testdata/cldr-fixture.db works).
    if (spec.kind == .localeupd) tls_server = try spawnHelper(&.{
        "openssl", "s_server",                     "-accept", try std.fmt.allocPrint(gpa, "127.0.0.1:{d}", .{guest_locale_port}), "-WWW", "-tls1_3", "-quiet",
        "-cert",   "lib/tls/moss-test-server.pem", "-key",    "lib/tls/moss-test-server.key",
    });
    defer if (tls_server) |*t| t.kill(io);
    const child = try startQemu(args.items);
    defer child.kill(io);
    if (spec.kind == .net) {
        if (!try httpProbe(spec, log_path, polls)) return false;
        if (!try tlsProbe(spec, log_path, polls)) return false;
    }
    if (spec.kind == .gpu) {
        if (!try gpuScreendump(spec, log_path, polls)) return false;
    }
    if (spec.kind == .term) {
        if (!try termScreendump(spec, log_path, polls)) return false;
    }
    if (spec.kind == .input) {
        if (!try inputInject(spec, log_path, polls)) return false;
    }
    if (spec.kind == .usb) {
        if (!try usbPlug(spec, log_path, polls)) return false;
    }
    if (spec.kind == .usbhid) {
        if (!try usbhidInject(spec, log_path, polls)) return false;
    }
    if (spec.kind == .ptr) {
        if (!try ptrInject(spec, log_path, polls)) return false;
    }
    if (spec.kind == .pointer) {
        if (!try pointerDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .guiclick) {
        if (!try guiclickDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .listdemo) {
        if (!try listdemoDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .explorer) {
        if (!try explorerDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .activity) {
        if (!try activityDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .console) {
        if (!try consoleDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .help) {
        if (!try helpDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .updgui) {
        if (!try softupdateDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .nodevm) {
        if (!try nodevmDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .desktop) {
        if (!try desktopDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .alttab) {
        if (!try alttabDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .topbar) {
        if (!try topbarDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .dock) {
        if (!try dockDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .seat) {
        if (!try seatDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .gseat) {
        if (!try gseatDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .comp) {
        if (!try compScreendump(spec, log_path, polls)) return false;
    }
    if (spec.kind == .focus) {
        if (!try focusDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .trust) {
        if (!try trustDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .gui) {
        if (!try guiDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .guilogin) {
        if (!try guiLoginDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .gtrust) {
        if (!try gtrustDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .gsession) {
        if (!try gsessionDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .firstboot) {
        if (!try firstbootDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .passform) {
        if (!try passformDrive(spec, log_path, polls, run_no)) return false;
    }
    if (spec.kind == .lconsole) {
        if (!try lconsoleDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .gisession) {
        if (!try gisessionDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .gboom) {
        if (!try gboomDrive(spec, log_path, polls, run_no)) return false;
        // The first boot ends here, hard: the machine is killed with the
        // fault a second old, as a crash or a pulled plug would end it.
        if (run_no == 1) {
            if (countOccurrences(readLog(log_path), "logkeep: keeping this boot's log as boot 1") != 1) return sfail(spec, log_path, "have the log keeper keep the first boot");
            return true; // `child.kill` above, as the function returns

        }
    }
    if (spec.kind == .cascade) {
        if (!try cascadeDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .editor) {
        if (!try editorDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .browser) {
        if (!try browserDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .webbar) {
        if (!try webbarDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .flipfake) {
        if (!try flipfakeDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .flipstand) {
        if (!try flipstandDrive(spec, log_path, polls, run_no)) return false;
    }
    if (spec.kind == .fliplate) {
        if (!try fliplateDrive(spec, log_path, polls, run_no)) return false;
    }
    if (spec.kind == .gfx) {
        if (!try gfxDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .terminal) {
        if (!try terminalDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .keys) {
        if (!try keysDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .guishell) {
        if (!try guishellDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .guishellro) {
        if (!try guishellroDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .display) {
        if (!try displayDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .largetext) {
        if (!try largetextDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .power) {
        if (!try powerDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .restart) {
        if (!try restartDrive(spec, log_path, polls, run_no)) return false;
    }
    if (spec.kind == .keptring) {
        if (!try keptringDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .notices) {
        if (!try noticesDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .noticeprefs) {
        if (!try noticePrefsDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .noticehub) {
        if (!try noticeHubDrive(spec, log_path, polls)) return false;
    }
    if (spec.kind == .noticetime) {
        if (!try noticeTimeDrive(spec, log_path, polls)) return false;
    }
    const verdict = watch(log_path, spec, extra, polls);
    if (!verdict.ok) reportFailure(spec.name, verdict.why, log_path);
    if (verdict.ok and spec.warm and run_no == 1) return warmSecond(spec, log_path, polls);
    return verdict.ok;
}

/// A warm drill's second run: the machine reset itself at the end of
/// the first (a restart, a panic with `panic=reset`) and boots again in
/// the same QEMU, its memory kept. The log from just after the first
/// run's pass line is the second boot's.
fn warmSecond(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    log_skip = 0;
    defer log_skip = 0;
    const all = readLogAll(log_path);
    const at = std.mem.indexOf(u8, all, spec.pass) orelse return sfail(spec, log_path, "find the first boot's end in the log");
    log_skip = std.mem.indexOfScalarPos(u8, all, at, '\n') orelse all.len;
    switch (spec.kind) {
        .restart => if (!try restartDrive(spec, log_path, polls, 2)) return false,
        else => {},
    }
    const verdict = watch(log_path, spec, spec.second_run_extra, polls);
    if (!verdict.ok) reportFailure(spec.name, verdict.why, log_path);
    return verdict.ok;
}

/// The graphical drill's host side: once the driver says its scanout is
/// up, screendump the display over QMP and confirm we got a real image —
/// the "real pixels" half of the check (the in-guest readback is the
/// deterministic half). The exact pixel-pattern assertion is tied to
/// what gpusvc draws and lands with it.
fn gpuScreendump(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gpu: surface committed") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the gpu client never committed a surface", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    if (!q.screendump(ppm_path)) {
        reportFailure(spec.name, "QMP screendump failed", log_path);
        return false;
    }
    const img = readPpm(ppm_path) orelse {
        reportFailure(spec.name, "the screendump was not a readable image", log_path);
        return false;
    };
    if (img.w == 0 or img.h == 0) {
        reportFailure(spec.name, "the screendump had no pixels", log_path);
        return false;
    }
    // The client fills the surface with colour A and commits it, then a
    // centred 200x120 rect with colour B and commits just that rect. So
    // the centre pixel must be B and a pixel well outside the rect must
    // be A — proving the surface path, a full commit, and a partial
    // damage-rect commit (whose copy walks the framebuffer chunks).
    const inside = pixelAt(img, img.w / 2, img.h / 2);
    const outside = pixelAt(img, 60, 60);
    if (!eqRgb(inside, 0xCC, 0x88, 0x22)) {
        std.debug.print("[FAIL] {s}: centre pixel {any}, wanted (204,136,34)\n", .{ spec.name, inside });
        reportFailure(spec.name, "the damage-rect commit did not show", log_path);
        return false;
    }
    if (!eqRgb(outside, 0x22, 0x44, 0x66)) {
        std.debug.print("[FAIL] {s}: corner pixel {any}, wanted (34,68,102)\n", .{ spec.name, outside });
        reportFailure(spec.name, "the full commit did not show", log_path);
        return false;
    }
    return true;
}

fn pixelAt(img: Ppm, x: usize, y: usize) [3]u8 {
    const o = (y * img.w + x) * 3;
    return .{ img.px[o], img.px[o + 1], img.px[o + 2] };
}
fn eqRgb(p: [3]u8, r: u8, g: u8, b: u8) bool {
    return p[0] == r and p[1] == g and p[2] == b;
}

/// The terminal drill's host side: once the terminal says it rendered,
/// screendump and check the glyph grid — the cursor block is a solid
/// white cell (font-independent, so a deterministic anchor), the text
/// area has white glyph pixels, and a blank cell stayed black (no bleed).
fn termScreendump(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "term: rendered") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the terminal never rendered", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    if (!q.screendump(ppm_path)) {
        reportFailure(spec.name, "QMP screendump failed", log_path);
        return false;
    }
    const img = readPpm(ppm_path) orelse {
        reportFailure(spec.name, "the screendump was not a readable image", log_path);
        return false;
    };
    // The cursor block sits on the last row (the demo scrolls past the
    // bottom): a solid white cell at column 0. The cell size depends on the
    // font, so scan the bottom-left corner for the solid-white block rather
    // than a fixed pixel.
    if (img.w < 8 or img.h < 480) {
        reportFailure(spec.name, "the terminal surface was too small", log_path);
        return false;
    }
    var cursor = false;
    {
        var y: usize = img.h - 44;
        while (y < img.h) : (y += 1) {
            var x: usize = 0;
            while (x < 10) : (x += 1) {
                if (eqRgb(pixelAt(img, x, y), 0xFF, 0xFF, 0xFF)) cursor = true;
            }
        }
    }
    if (!cursor) {
        reportFailure(spec.name, "the cursor block was not drawn", log_path);
        return false;
    }
    // Glyphs in the top-left text region (anti-aliased, so any bright
    // pixel, not necessarily pure white).
    var any_glyph = false;
    for (0..24) |y| for (0..64) |x| {
        const p = pixelAt(img, x, y);
        if (p[0] > 0x80 and p[1] > 0x80 and p[2] > 0x80) any_glyph = true;
    };
    if (!any_glyph) {
        reportFailure(spec.name, "no glyphs were rendered", log_path);
        return false;
    }
    // The right half of a short text row stayed black (no run-away fill).
    if (!eqRgb(pixelAt(img, 600, 8), 0, 0, 0)) {
        reportFailure(spec.name, "text bled into a blank cell", log_path);
        return false;
    }
    return true;
}

/// The input drill's host side: once the driver says it is ready, inject
/// two key presses over QMP. The driver decodes them, logs each keycode,
/// and exits after the expected count — so a clean shutdown (the PASS)
/// is itself the proof the events were received and decoded.
/// The pointer drill: once inputsvc's tablet driver is ready, move the
/// absolute cursor to the centre and click, then confirm the driver
/// decoded a frame at that position and the left-button press.
fn ptrInject(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "ptr: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the pointer driver never became ready", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // Move to the centre of the tablet's 0..32767 range, then click.
    if (!q.sendPointer(16384, 16384)) {
        reportFailure(spec.name, "QMP could not move the pointer", log_path);
        return false;
    }
    if (!q.sendClick(true) or !q.sendClick(false)) {
        reportFailure(spec.name, "QMP could not click", log_path);
        return false;
    }
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        // The driver logs a frame at the injected position (16384) and,
        // on the press, "ptr: click".
        if (std.mem.indexOf(u8, content, "x=16384") != null and
            std.mem.indexOf(u8, content, "ptr: click") != null) return true;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the pointer frames were not decoded", log_path);
            return false;
        }
    }
}

/// The compositor pointer drill: once the client's window is up, move the
/// absolute cursor over it and click, confirm the client received the
/// routed pointer event on its surface, and screendump to confirm the
/// compositor drew the cursor arrow there.
fn pointerDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "pointer: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the pointer client never came up", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // The client's window is (200,150)+300x200 on the scanout; aim the
    // cursor at (350,249) (its centre), so the hotspot's white fill lands at
    // (351,251) over the window's blue. abs = pos * 32768 / dim.
    const cax = @as(u32, @intCast(@as(u64, 350) * 32768 / scanout_w));
    const cay = @as(u32, @intCast(@as(u64, 249) * 32768 / scanout_h));
    if (!q.sendPointer(cax, cay)) {
        reportFailure(spec.name, "QMP could not move the pointer", log_path);
        return false;
    }
    if (!q.sendClick(true) or !q.sendClick(false)) {
        reportFailure(spec.name, "QMP could not click", log_path);
        return false;
    }
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "pointer: click") != null) break;
        if (std.mem.indexOf(u8, content, "pointer: wrong-surface") != null) {
            reportFailure(spec.name, "the click was routed to the wrong surface", log_path);
            return false;
        }
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the click never reached the client", log_path);
            return false;
        }
    }
    // The cursor's hotspot is the tip at (350,249): its outline is black
    // there and its white fill is a pixel down-right, over the window's
    // solid blue fill (0,68,136). Confirm the compositor drew it.
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    if (!q.screendump(ppm_path)) {
        reportFailure(spec.name, "QMP screendump failed", log_path);
        return false;
    }
    const img = readPpm(ppm_path) orelse {
        reportFailure(spec.name, "the screendump was not a readable image", log_path);
        return false;
    };
    if (!eqRgb(pixelAt(img, 351, 251), 0xFF, 0xFF, 0xFF)) {
        std.debug.print("[FAIL] {s}: no cursor fill at (351,251): {any}\n", .{ spec.name, pixelAt(img, 351, 251) });
        reportFailure(spec.name, "the compositor did not draw the cursor", log_path);
        return false;
    }
    if (!eqRgb(pixelAt(img, 260, 320), 0, 68, 136)) {
        std.debug.print("[FAIL] {s}: window fill wrong at (260,320): {any}\n", .{ spec.name, pixelAt(img, 260, 320) });
        reportFailure(spec.name, "the client window did not render", log_path);
        return false;
    }
    return true;
}

/// The scanout centre a GUI logged for a widget id ("gui: widget <id> at
/// X,Y"), or null if not present yet.
fn widgetCenter(content: []const u8, id: []const u8) ?[2]u32 {
    var buf: [64]u8 = undefined;
    const marker = std.fmt.bufPrint(&buf, "gui: widget {s} at ", .{id}) catch return null;
    const i = std.mem.lastIndexOf(u8, content, marker) orelse return null;
    var p = i + marker.len;
    var x: u32 = 0;
    while (p < content.len and content[p] >= '0' and content[p] <= '9') : (p += 1) x = x * 10 + (content[p] - '0');
    if (p >= content.len or content[p] != ',') return null;
    p += 1;
    var y: u32 = 0;
    while (p < content.len and content[p] >= '0' and content[p] <= '9') : (p += 1) y = y * 10 + (content[p] - '0');
    return .{ x, y };
}

/// The id of the last widget a GUI logged (`marker` is "[tag] gui:
/// widget ") whose id begins with `prefix`, copied into `out` (at most
/// 15 bytes, the rest zero): a field whose id is renewed by a counter.
fn lastWidgetId(content: []const u8, marker: []const u8, prefix: []const u8, out: *[16]u8) ?[]const u8 {
    var buf: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s}{s}", .{ marker, prefix }) catch return null;
    const i = std.mem.lastIndexOf(u8, content, key) orelse return null;
    const start = i + marker.len;
    const end = std.mem.indexOfScalarPos(u8, content, start, ' ') orelse return null;
    if (end - start >= out.len) return null;
    @memset(out, 0);
    @memcpy(out[0 .. end - start], content[start..end]);
    return out[0 .. end - start];
}

/// The compositor's scanout size (gpusvc's fb_w/fb_h) at boot; the
/// tablet is absolute (0..32767), so a scanout point scales by these to
/// a tablet one.
threadlocal var scanout_w: u32 = 1280;
threadlocal var scanout_h: u32 = 1024;

/// Move the cursor over a scanout point and click (down then up). Scanout
/// coordinates scale to the tablet's 0..32767 range.
fn clickScanout(q: *Qmp, cx: u32, cy: u32) bool {
    const ax = @as(u32, @intCast(@as(u64, cx) * 32768 / scanout_w));
    const ay = @as(u32, @intCast(@as(u64, cy) * 32768 / scanout_h));
    if (!q.sendPointer(ax, ay)) return false;
    return q.sendClick(true) and q.sendClick(false);
}

/// Move the absolute pointer to a scanout pixel (no click).
fn moveScanout(q: *Qmp, cx: u32, cy: u32) bool {
    const ax = @as(u32, @intCast(@as(u64, cx) * 32768 / scanout_w));
    const ay = @as(u32, @intCast(@as(u64, cy) * 32768 / scanout_h));
    return q.sendPointer(ax, ay);
}

/// The mshl GUI pointer drill: click the counter's "increment" then
/// "quit" buttons (by the scanout centres the runtime logged) and confirm
/// the app updated its state via the clicks (final count = 1).
fn guiclickDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    var inc: [2]u32 = undefined;
    var quit: [2]u32 = undefined;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (widgetCenter(content, "inc")) |c1| {
            if (widgetCenter(content, "quit")) |c2| {
                inc = c1;
                quit = c2;
                break;
            }
        }
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the GUI never advertised its widget boxes", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // A press dragged onto another button must cancel, not activate either
    // action. The final count below also catches activation on mouse-down.
    if (!moveScanout(&q, inc[0], inc[1]) or !q.sendClick(true)) return false;
    sleepMs(150);
    if (!moveScanout(&q, quit[0], quit[1]) or !q.sendClick(false)) return false;
    sleepMs(150);
    // Click increment; give the app a moment to update and re-park before
    // clicking quit (a pointer event with no reader parked is dropped).
    if (!clickScanout(&q, inc[0], inc[1])) {
        reportFailure(spec.name, "QMP could not click increment", log_path);
        return false;
    }
    sleepMs(500);
    if (!clickScanout(&q, quit[0], quit[1])) {
        reportFailure(spec.name, "QMP could not click quit", log_path);
        return false;
    }
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: done count=1") != null) return true;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the clicks did not drive the GUI to count=1", log_path);
            return false;
        }
    }
}

/// A list's row geometry from "gui: list <id> cx=.. rows_top=.. row_h=.. sb=..".
fn parseListGeom(content: []const u8, id: []const u8) ?[4]u32 {
    var kb: [48]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "gui: list {s} ", .{id}) catch return null;
    const at = std.mem.lastIndexOf(u8, content, key) orelse return null;
    const line = content[at..];
    const eol = std.mem.indexOfScalar(u8, line, '\n') orelse return null;
    const seg = line[0..eol];
    return .{
        parseAfter(seg, "cx=") orelse return null,
        parseAfter(seg, "rows_top=") orelse return null,
        parseAfter(seg, "row_h=") orelse return null,
        parseAfter(seg, "sb=") orelse return null,
    };
}

/// The row count of list `id` as last logged ("gui: list <id> … count=N").
fn listCount(content: []const u8, id: []const u8) u32 {
    var kb: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "gui: list {s} ", .{id}) catch return 0;
    const at = std.mem.lastIndexOf(u8, content, key) orelse return 0;
    const eol = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
    return parseAfter(content[at..eol], "count=") orelse 0;
}

/// Open the browser's Site panel and leave it open with list `id`
/// showing a second row (node 2, once membership has gossiped).
///
/// Site toggles the panel, and this went by the clock: click, wait a
/// second (later four), and click again if the list was not there. On
/// a loaded host the first click's panel was only slow to draw, the
/// second closed it, and the list line the first had logged was then
/// read as "open, two rows": the row's click landed on the page, and
/// the drill failed as "the page was not hosted on node 2" (one run
/// in a hundred at the gate's load, 2026-12-09). It goes by what the
/// program says now: a click is done when it logs `action site`, the
/// panel is open after an odd number of those, and its list counts
/// only when it was logged after the last of them.
fn openSiteList(spec: Spec, log1: []const u8, q: *Qmp, id: []const u8, never: []const u8) bool {
    var kb: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "gui: list {s} ", .{id}) catch return false;
    const act = "gui: action site";
    var tries: usize = 0;
    while (tries < 40) : (tries += 1) {
        const before = std.mem.count(u8, readLog(log1), act);
        const site = widgetCenter(readLog(log1), "site") orelse return sfail(spec, log1, "find the Site button");
        if (!clickScanout(q, site[0], site[1])) return sfail(spec, log1, "click Site");
        var waited: u32 = 0;
        while (std.mem.count(u8, readLog(log1), act) <= before) : (waited += poll_ms) {
            if (waited > 30_000) return sfail(spec, log1, "have a click on Site acted on");
            sleepMs(poll_ms);
        }
        if (before % 2 == 0) {
            // Open: its list is logged when it is drawn.
            waited = 0;
            while (waited <= 15_000) : (waited += poll_ms) {
                const content = readLog(log1);
                const acted = std.mem.lastIndexOf(u8, content, act).?;
                if (std.mem.lastIndexOf(u8, content, key)) |at| {
                    if (at > acted) {
                        if (listCount(content, id) >= 2) return true;
                        break; // open, and node 2 is not in it yet
                    }
                }
                sleepMs(poll_ms);
            }
        }
        sleepMs(500);
    }
    reportFailure(spec.name, never, log1);
    return false;
}

fn waitListGeom(spec: Spec, log_path: []const u8, polls: *u64, id: []const u8) ?[4]u32 {
    var n: u64 = 0;
    while (true) {
        const content = readLog(log_path);
        if (parseListGeom(content, id)) |g| return g;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            var mb: [96]u8 = undefined;
            reportFailure(spec.name, std.fmt.bufPrint(&mb, "the list {s} never logged its geometry", .{id}) catch "a list never logged its geometry", log_path);
            return null;
        }
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
    }
}

/// Wait until the list `id`'s last logged line counts `want` rows: a
/// search that narrows a list is done when the list says so, not after a
/// sleep (a loaded machine took longer than 600 ms once, 2026-12-13).
fn waitListCount(spec: Spec, log_path: []const u8, polls: *u64, id: []const u8, want: u32) bool {
    var n: u64 = 0;
    while (true) {
        const content = readLog(log_path);
        if (listCount(content, id) == want) return true;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) return false;
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
    }
}

/// The unsigned integer immediately after `key` in `s` (up to a space/CR/end).
fn parseAfter(s: []const u8, key: []const u8) ?u32 {
    const at = std.mem.indexOf(u8, s, key) orelse return null;
    var r = s[at + key.len ..];
    var n: usize = 0;
    while (n < r.len and r[n] >= '0' and r[n] <= '9') n += 1;
    if (n == 0) return null;
    return std.fmt.parseInt(u32, r[0..n], 10) catch null;
}

/// The scrollable-list widget drill: the GUI opens a 30-row list. Click the
/// scrollbar's lower half to page down (proving the viewport scrolls), then
/// click the now-top row and click it again to open it — the app reports
/// which row. An opened row well past the top proves the click hit-test,
/// scrolling, selection, and activation all work together.
fn listdemoDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "gui: ready", 1, "the list demo never came up", spec, polls)) return false;
    const g = waitListGeom(spec, log_path, polls, "items") orelse {
        reportFailure(spec.name, "could not parse the list's row geometry", log_path);
        return false;
    };
    const cx = g[0];
    const rows_top = g[1];
    const row_h = g[2];
    const sb = g[3];
    _ = sb;
    _ = cx;
    _ = rows_top;
    _ = row_h;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // Arrow the selection down 12 rows — well past the viewport, so the list
    // must auto-scroll to keep it visible — then Enter to open it.
    var k: usize = 0;
    while (k < 12) : (k += 1) {
        if (!q.sendKey("down")) {
            reportFailure(spec.name, "QMP could not send a down key", log_path);
            return false;
        }
        sleepMs(90);
    }
    if (!q.sendKey("ret")) {
        reportFailure(spec.name, "QMP could not send Enter", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "listdemo: opened row", 1, "arrow keys + Enter did not open a row", spec, polls)) return false;
    const opened = parseAfter(readLog(log_path), "listdemo: opened row") orelse {
        reportFailure(spec.name, "could not parse the opened row", log_path);
        return false;
    };
    if (opened != 12) {
        var b: [96]u8 = undefined;
        reportFailure(spec.name, std.fmt.bufPrint(&b, "arrow-nav landed on row {d}, expected 12 (selection/scroll off)", .{opened}) catch "wrong row", log_path);
        return false;
    }
    return true;
}

/// The file explorer drill: the two-pane explorer opens at the disk root.
/// Click the first row (directories sort first, so it is a folder) to
/// select it, Enter to open it, then close the window — the app reports the
/// path it was at. A non-empty closing path proves the click hit-test,
/// activation, and navigation into a directory worked.
/// The rect a page leaf was painted at, from `gui: page <id> at X,Y
/// size WxH` (scanout coordinates), the last one logged.
fn pageRect(content: []const u8, id: []const u8) ?[4]u32 {
    const key = std.fmt.allocPrint(gpa, "gui: page {s} at ", .{id}) catch return null;
    const at = std.mem.lastIndexOf(u8, content, key) orelse return null;
    const rest = content[at + key.len ..];
    const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    var it = std.mem.tokenizeAny(u8, rest[0..nl], ", sizex\r");
    var out: [4]u32 = undefined;
    for (&out) |*v| v.* = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    return out;
}

/// The browser's scroll, by the wheel: a long page (boot/web/long.html:
/// a fixed header parked above the viewport, a sticky side menu that
/// scrolls, pictures and tables) is wheeled down twenty notches over
/// its text. The page says what the gesture cost on the idle after it
/// (`webpage: scrolled …`, printed here: the drill's numbers for
/// DESIGN's table), and no step may have been painted whole but for its
/// size — a fixed or sticky box once made every step a whole paint. The
/// pointer moves a little between notches, as a hand does: the moves
/// are held until the scroll is over, so the app hears nothing in it
/// (on the Pi a hover a notch redrew the window). The sticky menu
/// must still be at the top of the page's rect, painted where it
/// stuck, and the text beside it.
/// The number just before `key` in a line ("3" in "… 3 painted whole").
fn numberBefore(line: []const u8, key: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, line, key) orelse return null;
    var start = at;
    while (start > 0 and std.ascii.isDigit(line[start - 1])) start -= 1;
    if (start == at) return null;
    return std.fmt.parseInt(u64, line[start..at], 10) catch null;
}

/// The number just after `key` in a line.
fn numberAfter(line: []const u8, key: []const u8) ?u64 {
    const at = (std.mem.indexOf(u8, line, key) orelse return null) + key.len;
    var end = at;
    while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
    if (end == at) return null;
    return std.fmt.parseInt(u64, line[at..end], 10) catch null;
}

fn browserScroll(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, field: [2]u32) !bool {
    if (!clickScanout(q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the long page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const done = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    if (!q.typeText("http://www.moss.test:8080/long.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: long\"", 1, "the long page never loaded", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: load done", done, "the long page never finished loading", spec, polls)) return false;
    const r = pageRect(readLog(log_path), "t2") orelse return sfail(spec, log_path, "parse the long page's rect");
    if (!moveScanout(q, r[0] + r[2] * 2 / 3, r[1] + r[3] / 2)) return false;
    sleepMs(1000); // the idle after the load: the pictures in view arrive
    const said = countOccurrences(readLog(log_path), " pointer moves held");
    const px = r[0] + r[2] * 2 / 3;
    const py = r[1] + r[3] / 2;
    for (0..20) |i| {
        if (!q.sendButton("wheel-down", true) or !q.sendButton("wheel-down", false)) return false;
        // A hand on the mouse moves it a little as it wheels: the page
        // holds those moves until the scroll is over.
        if (i % 4 == 1 and !moveScanout(q, px + @as(u32, @intCast(i % 3)) * 3, py + 2)) return false;
        sleepMs(40);
    }
    // The whole line: a log read mid-write ends early.
    if (!try waitLogN(log_path, " pointer moves held", said + 1, "the page never said what the scroll cost", spec, polls)) return false;
    const log = readLog(log_path);
    const at = std.mem.lastIndexOf(u8, log, "webpage: scrolled ").?;
    const line = log[at .. std.mem.indexOfScalarPos(u8, log, at, '\n') orelse log.len];
    const at2 = std.mem.lastIndexOf(u8, log, "webpage: that scroll ") orelse return sfail(spec, log_path, "the scroll's second line is missing");
    const line2 = log[at2 .. std.mem.indexOfScalarPos(u8, log, at2, '\n') orelse log.len];
    std.debug.print("{s}: {s}\n{s}: {s}\n", .{ spec.name, line, spec.name, line2 });
    // A step may be painted whole only for its size (notches folded
    // while the page was busy, as under emulation): `K whole (K a view
    // or more)`.
    const whole = numberBefore(line, " whole (") orelse return sfail(spec, log_path, "parse the scroll line");
    const by_size = numberAfter(line, " whole (") orelse return sfail(spec, log_path, "parse the scroll line");
    if (whole != by_size) return sfail(spec, log_path, "a scroll step over the fixed and sticky boxes was painted whole");
    // The sticky menu stays put once stuck and keeps its pixels, and the
    // rows that stay are moved, not painted (`moved N`, 2026-12-18).
    if (std.mem.indexOf(u8, line, " kept 0;") != null) return sfail(spec, log_path, "the stuck sticky menu was painted again every step");
    if (std.mem.indexOf(u8, line, " moved 0,") != null) return sfail(spec, log_path, "the rows a step keeps were painted again");
    if (std.mem.indexOf(u8, line2, " 0 events to the app") == null) return sfail(spec, log_path, "the scroll sent the app events (a hover in the middle of a scroll)");
    if (std.mem.indexOf(u8, line2, " 0 pointer moves held") != null) return sfail(spec, log_path, "the pointer moves in the scroll were not held for its end");
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/browser-scroll.ppm");
    const img = readPpm(check_dir ++ "/browser-scroll.ppm") orelse return sfail(spec, log_path, "read the scroll screendump");
    const r2 = pageRect(readLog(log_path), "t2") orelse return false;
    // Text is blended at its edges: the menu's links counted as any
    // clearly blue pixel, the article's text as any dark one.
    var menu: usize = 0;
    var text: usize = 0;
    var yy: usize = r2[1];
    while (yy < r2[1] + r2[3] and yy < img.h) : (yy += 1) {
        var xx: usize = r2[0];
        while (xx < r2[0] + r2[2] and xx < img.w) : (xx += 1) {
            const p = pixelAt(img, xx, yy);
            if (xx < r2[0] + 220 and yy < r2[1] + 400) {
                if (@as(u16, p[2]) > @as(u16, p[0]) + 60) menu += 1;
            } else if (xx >= r2[0] + 220 and @as(u16, p[0]) + p[1] + p[2] < 200) text += 1;
        }
    }
    if (menu < 200 or text < 2000) {
        var b: [112]u8 = undefined;
        reportFailure(spec.name, std.fmt.bufPrint(&b, "after the scroll the sticky menu ({d} px) or the text ({d} px) is not painted", .{ menu, text }) catch "scroll paint", log_path);
        return false;
    }
    return true;
}

/// Scrolling while the page is busy (boot/web/busy.html): once loaded,
/// its script runs three seconds without giving its loop back, and
/// wheel notches sent then must move the window at once — the window
/// moves the page's tile (an asynchronous scroll) — and the page must
/// catch up when its script is done, its fixed header back at the top.
/// Then a page whose non-passive wheel listener cancels every wheel
/// (boot/web/wheel.html): the window asks it first, and does not move.
/// One busy page (boot/web/NAME.html: a 3 s loop after its load) scrolled
/// a notch while it loops: the window moves its tile at once, its pinned
/// boxes held still (`opaque_header`: busy.html's #123456 header still at
/// the top), and what it composed is the page's own frame when the page
/// catches up (within a rounding a pixel, translucent boxes included).
fn busyScroll(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, field: [2]u32, name: []const u8, nth: usize, opaque_header: bool) !bool {
    var ub: [96]u8 = undefined;
    var tb: [96]u8 = undefined;
    if (!clickScanout(q, field[0], field[1])) return sfail(spec, log_path, "click the address field for a busy page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const done = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    const loops = countOccurrences(readLog(log_path), "page t2: title \"moss fixture: busy looping\"");
    const dones = countOccurrences(readLog(log_path), "page t2: title \"moss fixture: busy done\"");
    const lines = countOccurrences(readLog(log_path), "page t2: the window scrolled ");
    if (!q.typeText(std.fmt.bufPrint(&ub, "http://www.moss.test:8080/{s}.html", .{name}) catch return false) or !q.sendKey("ret")) return false;
    _ = &tb;
    if (!try waitLogN(log_path, "page t2: load done", done, "a busy page never finished loading", spec, polls)) return false;
    const r = pageRect(readLog(log_path), "t2") orelse return sfail(spec, log_path, "parse the busy page's rect");
    const px = r[0] + r[2] / 2;
    const py = r[1] + r[3] / 2;
    if (!moveScanout(q, px, py)) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: busy looping\"", loops + nth, "a busy page's script never started its loop", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/browser-busy-0.ppm");
    const before_img = readPpm(check_dir ++ "/browser-busy-0.ppm") orelse return sfail(spec, log_path, "read the busy screendump");
    // One notch: inside the tile's rows below the view (half a view), so
    // everything the window shows is the page's own pixels.
    if (!q.sendButton("wheel-down", true) or !q.sendButton("wheel-down", false)) return false;
    sleepMs(400); // the smooth step's 120 ms, and the window's frame
    _ = q.screendump(check_dir ++ "/browser-busy-1.ppm");
    const during_img = readPpm(check_dir ++ "/browser-busy-1.ppm") orelse return sfail(spec, log_path, "read the busy screendump");
    const body: [4]u32 = .{ r[0], r[1] + 80, r[2], r[3] -| 80 };
    const area = @as(usize, r[2]) * r[3];
    // The screendump must have been taken while the page was still in
    // its loop: else this proves nothing.
    if (countOccurrences(readLog(log_path), "page t2: title \"moss fixture: busy done\"") != dones) return sfail(spec, log_path, "a busy page's loop was over before the window was photographed (the drill was too slow to prove anything)");
    const moved_px = countDiffIn(before_img, during_img, body);
    if (moved_px * 10 < @as(usize, body[2]) * body[3]) return sfail(spec, log_path, "the window did not scroll while the page was busy (its rect looks as it did)");
    // The fixed header held at the top while the content moved.
    if (opaque_header and !eqRgb(pixelAt(during_img, px, r[1] + 5), 0x12, 0x34, 0x56)) return sfail(spec, log_path, "the fixed header moved with the content while the page was busy");
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: busy done\"", dones + 1, "a busy page's loop never ended", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: the window scrolled ", lines + 1, "the window never said what it scrolled without the page", spec, polls)) return false;
    const log = readLog(log_path);
    const at = std.mem.lastIndexOf(u8, log, "page t2: the window scrolled ").?;
    const line = log[at .. std.mem.indexOfScalarPos(u8, log, at, '\n') orelse log.len];
    std.debug.print("{s}: {s}: {s}\n", .{ spec.name, name, line });
    const worst = numberAfter(line, "later (worst ") orelse return sfail(spec, log_path, "parse the window's scroll line");
    if (worst < 1000) return sfail(spec, log_path, "the page caught up with the window's scroll too soon to have been busy");
    if ((numberBefore(line, " steps without") orelse 0) == 0) return sfail(spec, log_path, "the window scrolled no step without the page");
    if (!try waitLogN(log_path, "page t2: that scroll's window frames: ", lines + 1, "the window never said how it composed its frames", spec, polls)) return false;
    {
        const lg = readLog(log_path);
        const at2 = std.mem.lastIndexOf(u8, lg, "page t2: that scroll's window frames: ").?;
        const line2 = lg[at2 .. std.mem.indexOfScalarPos(u8, lg, at2, '\n') orelse lg.len];
        std.debug.print("{s}: {s}: {s}\n", .{ spec.name, name, line2 });
        if ((numberBefore(line2, " composed with pinned layers") orelse 0) == 0) return sfail(spec, log_path, "the window composed no frame with the pinned layers held");
    }
    // Caught up: the page's own frame is what the window had composed,
    // the header and what is under it included.
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/browser-busy-2.ppm");
    const after_img = readPpm(check_dir ++ "/browser-busy-2.ppm") orelse return sfail(spec, log_path, "read the busy screendump");
    const off_px = countNearIn(during_img, after_img, r, 4);
    std.debug.print("{s}: {s}: while busy the window's move changed {d} px; the page's own frame after differs from what it composed in {d} of {d} px\n", .{ spec.name, name, moved_px, off_px, area });
    if (off_px * 100 > area) return sfail(spec, log_path, "the page's frame after its loop is not what the window composed while it was busy");
    if (opaque_header and !eqRgb(pixelAt(after_img, px, r[1] + 5), 0x12, 0x34, 0x56)) return sfail(spec, log_path, "the fixed header is not at the top after the page caught up");
    return true;
}

/// How many pixels in a rect differ by more than `tol` in a channel.
fn countNearIn(a: Ppm, b: Ppm, rect: [4]u32, tol: u8) usize {
    var n: usize = 0;
    var y: usize = rect[1];
    while (y < rect[1] + rect[3] and y < a.h and y < b.h) : (y += 1) {
        var x: usize = rect[0];
        while (x < rect[0] + rect[2] and x < a.w and x < b.w) : (x += 1) {
            const pa = pixelAt(a, x, y);
            const pb = pixelAt(b, x, y);
            for (0..3) |k| if (@max(pa[k], pb[k]) - @min(pa[k], pb[k]) > tol) {
                n += 1;
                break;
            };
        }
    }
    return n;
}

/// The pinned page (boot/web/pinned.html: a translucent fixed header, two
/// view-tall sticky columns with solid grounds, a feed of cards with
/// pictures). Busy (`?busy`, a 3 s loop): a notch ahead of it, both
/// columns are still where they were, the feed moved under the header, no
/// row of ground (the notch is within the tile's sides), and the page's
/// own frame when it catches up is what the window composed. Under a live
/// site's load (`?load`: timer tasks and pictures arriving): a fling of
/// thirty notches, and how many of the window's moved frames showed
/// ground, said.
fn browserPinned(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, field: [2]u32) !bool {
    // Busy.
    if (!clickScanout(q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the pinned page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const done = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    const loops = countOccurrences(readLog(log_path), "page t2: title \"moss fixture: busy looping\"");
    const dones = countOccurrences(readLog(log_path), "page t2: title \"moss fixture: busy done\"");
    const lines = countOccurrences(readLog(log_path), "page t2: that scroll's window frames: ");
    if (!q.typeText("http://www.moss.test:8080/pinned.html?busy") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: load done", done, "the pinned page never finished loading", spec, polls)) return false;
    const r = pageRect(readLog(log_path), "t2") orelse return sfail(spec, log_path, "parse the pinned page's rect");
    if (!moveScanout(q, r[0] + r[2] / 2, r[1] + r[3] / 2)) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: busy looping\"", loops + 1, "the pinned page's loop never started", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/browser-pinned-0.ppm");
    const s0 = readPpm(check_dir ++ "/browser-pinned-0.ppm") orelse return sfail(spec, log_path, "read the pinned screendump");
    if (!q.sendButton("wheel-down", true) or !q.sendButton("wheel-down", false)) return false;
    sleepMs(400);
    _ = q.screendump(check_dir ++ "/browser-pinned-1.ppm");
    const s1 = readPpm(check_dir ++ "/browser-pinned-1.ppm") orelse return sfail(spec, log_path, "read the pinned screendump");
    if (countOccurrences(readLog(log_path), "page t2: title \"moss fixture: busy done\"") != dones) return sfail(spec, log_path, "the pinned page's loop was over before the window was photographed");
    // The columns (their inner parts, below the header) did not move.
    const left: [4]u32 = .{ r[0] + 4, r[1] + 100, 190, r[3] -| 110 };
    const right: [4]u32 = .{ r[0] + r[2] - 194, r[1] + 100, 190, r[3] -| 110 };
    const mid: [4]u32 = .{ r[0] + r[2] / 2 - 20, r[1] + 100, 40, r[3] -| 110 };
    const lmoved = countNearIn(s0, s1, left, 4);
    const rmoved = countNearIn(s0, s1, right, 4);
    const fmoved = countDiffIn(s0, s1, mid);
    std.debug.print("{s}: pinned: a notch ahead of the busy page: left column {d}, right column {d} of {d} px changed; the feed {d} of {d}\n", .{ spec.name, lmoved, rmoved, @as(usize, 190) * left[3], fmoved, @as(usize, 40) * mid[3] });
    if (lmoved * 100 > @as(usize, 190) * left[3] or rmoved * 100 > @as(usize, 190) * right[3]) return sfail(spec, log_path, "a sticky column moved with the page while it was busy");
    if (fmoved * 10 < @as(usize, 40) * mid[3]) return sfail(spec, log_path, "the feed did not move under the header while the page was busy");
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: busy done\"", dones + 1, "the pinned page's loop never ended", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: that scroll's window frames: ", lines + 1, "the window never said how it composed the pinned page", spec, polls)) return false;
    {
        const lg = readLog(log_path);
        const at = std.mem.lastIndexOf(u8, lg, "page t2: that scroll's window frames: ").?;
        const line = lg[at .. std.mem.indexOfScalarPos(u8, lg, at, '\n') orelse lg.len];
        std.debug.print("{s}: pinned: {s}\n", .{ spec.name, line });
        if ((numberBefore(line, " composed with pinned layers") orelse 0) == 0) return sfail(spec, log_path, "the window composed no frame of the pinned page with its layers held");
        if ((numberBefore(line, " of ") orelse 1) != 0) return sfail(spec, log_path, "a notch within the tile's sides showed ground");
    }
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/browser-pinned-2.ppm");
    const s2 = readPpm(check_dir ++ "/browser-pinned-2.ppm") orelse return sfail(spec, log_path, "read the pinned screendump");
    const off = countNearIn(s1, s2, r, 4);
    std.debug.print("{s}: pinned: the page's own frame after differs from what the window composed in {d} of {d} px\n", .{ spec.name, off, @as(usize, r[2]) * r[3] });
    if (off * 100 > @as(usize, r[2]) * r[3]) return sfail(spec, log_path, "the pinned page's own frame is not what the window composed");

    // A fling under a live site's load.
    if (!clickScanout(q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the loaded pinned page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const ldone = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    const lines2 = countOccurrences(readLog(log_path), "page t2: that scroll's window frames: ");
    if (!q.typeText("http://www.moss.test:8080/pinned.html?load") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: load done", ldone, "the loaded pinned page never finished loading", spec, polls)) return false;
    if (!moveScanout(q, r[0] + r[2] / 2, r[1] + r[3] / 2)) return false;
    sleepMs(800);
    for (0..30) |_| {
        if (!q.sendButton("wheel-down", true) or !q.sendButton("wheel-down", false)) return false;
        sleepMs(50);
    }
    if (!try waitLogN(log_path, "page t2: that scroll's window frames: ", lines2 + 1, "the window never said how the fling went", spec, polls)) return false;
    {
        const lg = readLog(log_path);
        const at = std.mem.lastIndexOf(u8, lg, "page t2: that scroll's window frames: ").?;
        const line = lg[at .. std.mem.indexOfScalarPos(u8, lg, at, '\n') orelse lg.len];
        std.debug.print("{s}: pinned fling under load: {s}\n", .{ spec.name, line });
    }
    return true;
}

fn browserBusy(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, field: [2]u32) !bool {
    if (!try busyScroll(spec, log_path, polls, q, field, "busy", 1, true)) return false;
    if (!try busyScroll(spec, log_path, polls, q, field, "glass", 1, false)) return false;
    const r = pageRect(readLog(log_path), "t2") orelse return sfail(spec, log_path, "parse the busy page's rect");
    const px = r[0] + r[2] / 2;
    const py = r[1] + r[3] / 2;

    // The wheel a listener cancels.
    if (!clickScanout(q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the wheel page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const wdone = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    if (!q.typeText("http://www.moss.test:8080/wheel.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: load done", wdone, "the wheel page never finished loading", spec, polls)) return false;
    if (!moveScanout(q, px, py)) return false;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/browser-wheel-0.ppm");
    const w0 = readPpm(check_dir ++ "/browser-wheel-0.ppm") orelse return sfail(spec, log_path, "read the wheel screendump");
    _ = pixelAt(w0, px, py);
    for (0..3) |_| {
        if (!q.sendButton("wheel-down", true) or !q.sendButton("wheel-down", false)) return false;
        sleepMs(60);
    }
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: wheel cancelled ", 1, "the page's wheel listener never heard the wheel", spec, polls)) return false;
    if (!try waitLogN(log_path, "webpage: a wheel listener cancelled the scroll", 1, "the page did not say its listener cancelled the scroll", spec, polls)) return false;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/browser-wheel-1.ppm");
    const w1 = readPpm(check_dir ++ "/browser-wheel-1.ppm") orelse return sfail(spec, log_path, "read the wheel screendump");
    if (countDiffIn(w0, w1, .{ r[0], r[1], r[2], r[3] }) * 100 > @as(usize, r[2]) * r[3]) return sfail(spec, log_path, "the window scrolled though the page's wheel listener cancelled it");
    if (std.mem.indexOf(u8, readLog(log_path), "its wheel listener did not answer") != null) return sfail(spec, log_path, "the window gave up waiting for an idle page's wheel listener");
    return true;
}

/// How many pixels differ between two screendumps inside a rect.
fn countDiffIn(a: Ppm, b: Ppm, rect: [4]u32) usize {
    var n: usize = 0;
    var y: usize = rect[1];
    while (y < rect[1] + rect[3] and y < a.h and y < b.h) : (y += 1) {
        var x: usize = rect[0];
        while (x < rect[0] + rect[2] and x < a.w and x < b.w) : (x += 1) if (!std.mem.eql(u8, &pixelAt(a, x, y), &pixelAt(b, x, y))) {
            n += 1;
        };
    }
    return n;
}

/// How many pixels of a colour lie inside a rect of a screendump.
fn countRgbIn(img: Ppm, rect: [4]u32, r: u8, g: u8, b: u8) usize {
    var n: usize = 0;
    var y: usize = rect[1];
    while (y < rect[1] + rect[3] and y < img.h) : (y += 1) {
        var x: usize = rect[0];
        while (x < rect[0] + rect[2] and x < img.w) : (x += 1) if (eqRgb(pixelAt(img, x, y), r, g, b)) {
            n += 1;
        };
    }
    return n;
}

/// The browser drill: sign in, open Web from the dock, and see the
/// fixture's front page — loaded over loopback TLS by a page domain —
/// painted with its heading's colour inside the page's rect; open a
/// second tab, type a URL for a page that paints a fake address bar,
/// and see the fake stay inside the page's rect while the real bar
/// above it is untouched; close that tab (its domain is reaped), quit
/// the window, log out. The leak bar closes the boot.
/// Lines that must all be in the log after `from`, in this order.
fn logInOrder(content: []const u8, from: usize, lines: []const []const u8) ?[]const u8 {
    var at = from;
    for (lines) |l| {
        const i = std.mem.indexOfPos(u8, content, at, l) orelse return l;
        at = i + l.len;
    }
    return null;
}

/// Wait until `lines` are all in the log after `from`, in order.
fn waitInOrder(spec: Spec, log_path: []const u8, polls: *u64, from: usize, lines: []const []const u8, why: []const u8) bool {
    var k: u64 = 0;
    while (true) : (k += 1) {
        const missing = logInOrder(readLog(log_path), from, lines) orelse return true;
        if (overdue(spec, k)) {
            std.debug.print("[FAIL] {s}: not seen in order: {s}\n", .{ spec.name, missing });
            reportFailure(spec.name, why, log_path);
            return false;
        }
        sleepMs(poll_ms);
        polls.* += 1;
    }
}

/// Key events in a page (boot/web/keys.html, which says every key
/// event on its console): UI Events' order for a letter (keydown,
/// keypress, beforeinput, input, keyup), Shift and a letter (Shift
/// alone is keydown and keyup only), an arrow (no keypress), a held
/// key's repeats (`repeat` true) and its one keyup, a keydown prevented
/// (no keypress, no text) and a beforeinput prevented (no input); then
/// the password field, which gets the same events. The keys are the
/// seat's words: real releases, the physical key's `code`.
fn webKeysDrive(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, field: [2]u32) !bool {
    if (!clickScanout(q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the keys page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    if (!q.typeText("http://www.moss.test:8080/keys.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: keys\"", 1, "the keys page never loaded", spec, polls)) return false;
    sleepMs(500);
    const r = pageRect(readLog(log_path), "t2") orelse return sfail(spec, log_path, "the keys page's rect");
    if (!clickScanout(q, r[0] + r[2] / 2, r[1] + r[3] - 20)) return sfail(spec, log_path, "click into the keys page");
    sleepMs(200);
    if (!q.sendKey("tab")) return false;
    if (!try waitLogN(log_path, "webpage: focus k at", 1, "Tab did not focus the keys page's text field", spec, polls)) return false;
    sleepMs(200);
    var from = readLog(log_path).len;
    if (!q.sendKey("a")) return false;
    if (!waitInOrder(spec, log_path, polls, from, &.{
        "keys: keydown a KeyA 65 loc=0 mods=- @k",
        "keys: keypress a KeyA 65 loc=0 mods=- char=97 @k",
        "keys: beforeinput a insertText composing=false @k",
        "keys: input a insertText composing=false value=a @k",
        "keys: keyup a KeyA 65 loc=0 mods=- @k",
    }, "a letter's events were not keydown, keypress, beforeinput, input, keyup")) return false;
    from = readLog(log_path).len;
    if (!q.chord("shift", "a")) return false;
    if (!waitInOrder(spec, log_path, polls, from, &.{
        "keys: keydown Shift ShiftLeft 16 loc=1 mods=S @k",
        "keys: keydown A KeyA 65 loc=0 mods=S @k",
        "keys: keypress A KeyA 65 loc=0 mods=S char=65 @k",
        "keys: input A insertText composing=false value=aA @k",
        "keys: keyup A KeyA 65 loc=0 mods=S @k",
        "keys: keyup Shift ShiftLeft 16 loc=1",
    }, "Shift and a letter were not their events")) return false;
    if (std.mem.indexOfPos(u8, readLog(log_path), from, "keys: keypress Shift") != null) return sfail(spec, log_path, "Shift alone had a keypress");
    from = readLog(log_path).len;
    if (!q.sendKey("left")) return false;
    if (!waitInOrder(spec, log_path, polls, from, &.{
        "keys: keydown ArrowLeft ArrowLeft 37 loc=0 mods=- @k",
        "keys: keyup ArrowLeft ArrowLeft 37 loc=0 mods=- @k",
    }, "an arrow was not keydown and keyup")) return false;
    if (std.mem.indexOfPos(u8, readLog(log_path), from, "keys: keypress ArrowLeft") != null) return sfail(spec, log_path, "an arrow had a keypress");
    from = readLog(log_path).len;
    const hold = "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":DOWN,\"key\":{\"type\":\"qcode\",\"data\":\"x\"}}}]}}";
    if (!q.execute(std.mem.replaceOwned(u8, gpa, hold, "DOWN", "true") catch return false)) return sfail(spec, log_path, "hold x");
    sleepMs(1000);
    if (!q.execute(std.mem.replaceOwned(u8, gpa, hold, "DOWN", "false") catch return false)) return sfail(spec, log_path, "let x go");
    if (!waitInOrder(spec, log_path, polls, from, &.{
        "keys: keydown x KeyX 88 loc=0 mods=- @k",
        "keys: keydown x KeyX 88 loc=0 mods=- repeat @k",
        "keys: keyup x KeyX 88 loc=0 mods=- @k",
    }, "a held key was not keydown, repeats, one keyup")) return false;
    {
        const after = readLog(log_path)[from..];
        const repeats = std.mem.count(u8, after, "keys: keydown x KeyX 88 loc=0 mods=- repeat @k");
        const ups = std.mem.count(u8, after, "keys: keyup x");
        std.debug.print("keys: x held 1000 ms in a page: {d} repeats, {d} keyup\n", .{ repeats, ups });
        if (repeats < 5 or ups != 1) return sfail(spec, log_path, "a held key's repeats or its keyup in a page");
    }
    // Prevented: q's keydown (nothing typed), w's beforeinput (no input).
    from = readLog(log_path).len;
    if (!q.sendKey("q") or !q.sendKey("w")) return false;
    if (!waitInOrder(spec, log_path, polls, from, &.{
        "keys: keydown q KeyQ 81 loc=0 mods=- @k",
        "keys: keyup q KeyQ 81",
        "keys: keydown w KeyW 87 loc=0 mods=- @k",
        "keys: beforeinput w insertText composing=false @k",
        "keys: keyup w KeyW 87",
    }, "the prevented keys' events")) return false;
    {
        const after = readLog(log_path)[from..];
        if (std.mem.indexOf(u8, after, "keys: keypress q") != null or std.mem.indexOf(u8, after, "keys: beforeinput q") != null) return sfail(spec, log_path, "a keydown prevented still typed");
        if (std.mem.indexOf(u8, after, "keys: input w") != null) return sfail(spec, log_path, "a beforeinput prevented still put its text in");
    }
    // The password field: the same events, the page's own.
    if (!q.sendKey("tab")) return false;
    if (!try waitLogN(log_path, "webpage: focus p at", 1, "Tab did not reach the password field", spec, polls)) return false;
    from = readLog(log_path).len;
    if (!q.sendKey("a")) return false;
    if (!waitInOrder(spec, log_path, polls, from, &.{
        "keys: keydown a KeyA 65 loc=0 mods=- @p",
        "keys: keypress a KeyA 65 loc=0 mods=- char=97 @p",
        "keys: beforeinput a insertText composing=false @p",
        "keys: input a insertText composing=false value=1 @p",
        "keys: keyup a KeyA 65 loc=0 mods=- @p",
    }, "the password field did not get a key's events")) return false;
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/browser-keys.ppm");
    return true;
}

/// A web field on German. The browser drill's system types US then
/// German (conf/keyboard-browser.msh: the addresses are typed on US,
/// and the drill need not open Settings). Back in the keys page's text field,
/// Control-Alt-Space moves to German: the key at US Y is z there (its
/// `code` still KeyY), and the dead acute then e is é (the dead key's
/// own keydown and keyup say "Dead", then é is keydown, keypress,
/// beforeinput, input). Control-Alt-Space again goes back to US.
fn webGermanDrive(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    // Back in the page, its text field, and German.
    const r = pageRect(readLog(log_path), "t2") orelse return sfail(spec, log_path, "the keys page's rect");
    const focused = countOccurrences(readLog(log_path), "webpage: focus k at");
    if (!clickScanout(q, r[0] + r[2] / 2, r[1] + r[3] - 20)) return sfail(spec, log_path, "click into the keys page again");
    sleepMs(200);
    if (!q.sendKey("tab")) return false;
    if (!try waitLogN(log_path, "webpage: focus k at", focused + 1, "Tab did not focus the keys page's text field again", spec, polls)) return false;
    const des = countOccurrences(readLog(log_path), "comp: the keyboard types DE");
    if (!q.chord2("ctrl", "alt", "spc")) return sfail(spec, log_path, "press Control-Alt-Space");
    if (!try waitLogN(log_path, "comp: the keyboard types DE", des + 1, "Control-Alt-Space did not move to German", spec, polls)) return false;
    sleepMs(200);
    const from = readLog(log_path).len;
    for ([_][]const u8{ "y", "equal", "e" }) |k| {
        if (!q.sendKey(k)) return sfail(spec, log_path, "type on German in the page");
        sleepMs(60);
    }
    if (!waitInOrder(spec, log_path, polls, from, &.{
        "keys: keydown z KeyY 89 loc=0 mods=- @k",
        "keys: keypress z KeyY 89 loc=0 mods=- char=122 @k",
        "keys: beforeinput z insertText composing=false @k",
        "keys: input z insertText composing=false value=",
        "keys: keyup z KeyY 89 loc=0 mods=- @k",
        "keys: keydown Dead Equal 187 loc=0 mods=- @k",
        "keys: keyup Dead Equal 187 loc=0 mods=- @k",
        "keys: keydown \u{e9} KeyE 69 loc=0 mods=- @k",
        "keys: keypress \u{e9} KeyE 69 loc=0 mods=- char=233 @k",
        "keys: beforeinput \u{e9} insertText composing=false @k",
        "keys: input \u{e9} insertText composing=false value=",
        "keys: keyup \u{e9} KeyE 69 loc=0 mods=- @k",
    }, "German's z and a dead-key \u{e9} were not their events in the page")) return false;
    if (std.mem.indexOfPos(u8, readLog(log_path), from, "keys: keypress Dead") != null) return sfail(spec, log_path, "a dead key had a keypress");
    const ens = countOccurrences(readLog(log_path), "comp: the keyboard types EN");
    if (!q.chord2("ctrl", "alt", "spc")) return sfail(spec, log_path, "press Control-Alt-Space back");
    if (!try waitLogN(log_path, "comp: the keyboard types EN", ens + 1, "Control-Alt-Space did not go back to US", spec, polls)) return false;
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/browser-keys-de.ppm");
    return true;
}

fn browserDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!try desktopSignIn(spec, log_path, polls, &q, "alice", "alice-pass")) return false;
    if (!try waitLogN(log_path, "topbar: ready", 1, "the desktop top bar never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: ready", 1, "the desktop dock never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "webfix: serving https", 1, "the TLS fixture never came up", spec, polls)) return false;
    // Web is pill 5 (order 55, after Settings, Demo, Files, Terminal, Editor).
    const pill = try waitDockItem(spec, log_path, polls, 5, 1, "could not parse the dock's Web pill") orelse return false;
    if (!clickScanout(&q, pill[0], pill[1])) return sfail(spec, log_path, "click the Web pill");
    if (!try waitLogN(log_path, "dock: activate browser", 1, "the Web pill did not launch the browser", spec, polls)) return false;
    // The first tab opens blank (a home page is a setting in the home);
    // the fixture's TLS front page is typed into it.
    if (!try waitLogN(log_path, "gui: widget url-t1 at", 1, "the first tab's address field never appeared", spec, polls)) return false;
    sleepMs(500);
    // The window's controls are its title row (2026-12-15): the address
    // field's centre is on the dots' line, above the page, and the
    // runtime said so. At 1.0x (the `+1x` row) it must be there; at the
    // session's 1.5x the runtime may put the row under the title row
    // (its log says which), and the field is then below the dots.
    if (!try browserTitleRow(spec, log_path, polls, &q)) return false;
    const field1 = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!clickScanout(&q, field1[0], field1[1])) return sfail(spec, log_path, "click the first address field");
    sleepMs(200);
    // Enter in the title row's field goes (there is no Go button).
    if (!q.typeText("https://www.moss.test:8443/") or !q.sendKey("ret")) return sfail(spec, log_path, "type the home URL and Enter");
    if (!try waitLogN(log_path, "page t1: load done", 1, "Enter in the title row's address field did not load the fixture over TLS", spec, polls)) return false;
    // The page's commit reaches the window on the next tick. Poll the
    // screendump for the heading rather than sleeping a fixed time: a
    // slow arrival is reported with its delay, and one that never comes
    // is waited out until the kernel's hang deadline prints its dump, so
    // the failure comes with the threads and notifications, not a blank
    // page and a guess (2026-10-09: one gate out of many showed the
    // window still "Loading" 700 ms after its own "load done" line).
    const r1 = pageRect(readLog(log_path), "t1") orelse {
        reportFailure(spec.name, "could not parse the first page's rect", log_path);
        return false;
    };
    // The page bleeds (2026-12-15): it runs the window's whole width,
    // no inset of the window's ground beside it.
    {
        const log = readLog(log_path);
        const at = std.mem.lastIndexOf(u8, log, "[browser] gui: placed y=") orelse return sfail(spec, log_path, "find the browser's placement");
        const line = log[at .. std.mem.indexOfScalarPos(u8, log, at, '\n') orelse log.len];
        const wx = parseAfter(line, " x=") orelse return sfail(spec, log_path, "parse the browser's x");
        const ww = parseAfter(line, " w=") orelse return sfail(spec, log_path, "parse the browser's width");
        if (r1[0] != wx or r1[2] != ww) {
            var b: [128]u8 = undefined;
            reportFailure(spec.name, std.fmt.bufPrint(&b, "the page does not run the window's width: page at x={d} w={d}, window x={d} w={d}", .{ r1[0], r1[2], wx, ww }) catch "page inset", log_path);
            return false;
        }
    }
    var heading: usize = 0;
    var waited_ms: u64 = 0;
    while (true) {
        _ = q.screendump(check_dir ++ "/browser-front.ppm");
        const front = readPpm(check_dir ++ "/browser-front.ppm") orelse return sfail(spec, log_path, "read the browser screendump");
        heading = countRgbIn(front, r1, 51, 102, 153);
        if (heading >= 20) break;
        if (waited_ms >= 75_000 or std.mem.indexOf(u8, readLog(log_path), "HANG") != null) {
            var b: [96]u8 = undefined;
            reportFailure(spec.name, std.fmt.bufPrint(&b, "the heading's colour is not in the page rect ({d} pixels) after {d} ms", .{ heading, waited_ms }) catch "no heading", log_path);
            return false;
        }
        const step: u64 = if (waited_ms < 3000) 100 else 1000;
        sleepMs(step);
        waited_ms += step;
    }
    if (waited_ms > 700) std.debug.print("[note] {s}: the front page's heading took {d} ms to reach the window after load done\n", .{ spec.name, waited_ms });
    // A second tab: its address field takes the keyboard as it opens
    // (`autofocus`), so the URL is typed with no click, and Enter goes.
    const newtab = widgetCenter(readLog(log_path), "newtab") orelse {
        reportFailure(spec.name, "could not find the New Tab button", log_path);
        return false;
    };
    if (!clickScanout(&q, newtab[0], newtab[1])) return sfail(spec, log_path, "click New Tab");
    if (!try waitLogN(log_path, "gui: widget url-t2 at", 1, "the second tab's address field never appeared", spec, polls)) return false;
    sleepMs(300);
    const field = widgetCenter(readLog(log_path), "url-t2") orelse return false;
    if (!q.typeText("http://www.moss.test:8080/spoof.html") or !q.sendKey("ret")) return sfail(spec, log_path, "type the URL into the new tab's field");
    if (!try waitLogN(log_path, "page t2: load done", 1, "the new tab's address field did not take the keyboard, or Enter did not load the spoof page", spec, polls)) return false;
    // Photographed until the page shows, a bounded while: once under
    // four drills at once the window was still taking the page's news
    // (url, title, load: a render each) 700 ms after its `load done`
    // (2026-12-15).
    var spoof: Ppm = undefined;
    var r2: [4]u32 = undefined;
    for (0..40) |_| {
        sleepMs(250);
        _ = q.screendump(check_dir ++ "/browser-spoof.ppm");
        spoof = readPpm(check_dir ++ "/browser-spoof.ppm") orelse return sfail(spec, log_path, "read the spoof screendump");
        r2 = pageRect(readLog(log_path), "t2") orelse {
            reportFailure(spec.name, "could not parse the second page's rect", log_path);
            return false;
        };
        if (eqRgb(pixelAt(spoof, r2[0] + 10, r2[1] + 10), 0xdd, 0x22, 0x22)) break;
    }
    // The fake bar is red inside the page's rect...
    if (!eqRgb(pixelAt(spoof, r2[0] + 10, r2[1] + 10), 0xdd, 0x22, 0x22)) {
        reportFailure(spec.name, "the spoof page's fake address bar was not painted inside its rect", log_path);
        return false;
    }
    // ...and nowhere above it: the real address field and the strip just
    // above the page keep their colours.
    const real = widgetCenter(readLog(log_path), "url-t2") orelse {
        reportFailure(spec.name, "could not find the second tab's address field after its load", log_path);
        return false;
    };
    if (eqRgb(pixelAt(spoof, real[0], real[1]), 0xdd, 0x22, 0x22)) {
        reportFailure(spec.name, "the fake address bar reached the real one", log_path);
        return false;
    }
    var above: usize = 0;
    var x: usize = r2[0];
    while (x < r2[0] + r2[2]) : (x += 1) if (eqRgb(pixelAt(spoof, x, r2[1] - 3), 0xdd, 0x22, 0x22)) {
        above += 1;
    };
    if (above != 0) {
        reportFailure(spec.name, "the page painted above its rect", log_path);
        return false;
    }
    // A form, from the keyboard: Tab into the page's first field, type a
    // name, Tab to the checkbox and tick it, Tab past the select to the
    // submit button and press it; the server echoes what it received.
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field again");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    if (!q.typeText("http://www.moss.test:8080/form.html") or !q.sendKey("ret")) return sfail(spec, log_path, "type the form URL and Enter");
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: form\"", 1, "the form page never loaded", spec, polls)) return false;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/browser-form.ppm");
    // Focus the page by clicking its empty lower half, then Tab through it.
    const r3 = pageRect(readLog(log_path), "t2") orelse return false;
    if (!clickScanout(&q, r3[0] + r3[2] / 2, r3[1] + r3[3] - 20)) return sfail(spec, log_path, "click into the page");
    sleepMs(200);
    if (!q.sendKey("tab")) return false;
    if (!try waitLogN(log_path, "webpage: focus name at", 1, "Tab did not focus the form's name field", spec, polls)) return false;
    if (!q.typeText("Moss Reader")) return sfail(spec, log_path, "type into the field");
    if (!q.sendKey("tab")) return false;
    if (!try waitLogN(log_path, "webpage: focus agree at", 1, "Tab did not reach the checkbox", spec, polls)) return false;
    if (!q.sendKey("spc")) return false;
    sleepMs(200);
    if (!q.sendKey("tab") or !q.sendKey("tab")) return false;
    if (!try waitLogN(log_path, "webpage: focus go at", 1, "Tab did not reach the submit button", spec, polls)) return false;
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: submitted\"", 1, "the form did not submit", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: url \"http://www.moss.test:8080/submit?name=Moss+Reader&agree=yes&colour=green&go=Send\"", 1, "the submitted query is not what was filled in", spec, polls)) return false;
    // The app takes the page's URL into its state on a tick (page events
    // arrive one per tick), and the address field follows it: the
    // submit's query is a URL the tab did not have. (Until 2026-12-15
    // the field was renumbered, `url-t2-1`, and held 64 bytes: this URL
    // showed as `…&agree=yes&colo`.)
    if (!try waitLogN(log_path, "gui: field url-t2 follows the view", 1, "the address field did not follow the submitted URL", spec, polls)) return false;
    // Bookmark the result (Bookmarks > Bookmark This Page: the title
    // row's glyph is optional, and at 1.5x the row leaves it to the
    // menu), then find a word on it.
    if (!try waitLogN(log_path, "topbar: menu Bookmarks cx=", 1, "the browser's Bookmarks menu was not published", spec, polls)) return false;
    if (!try openAppMenu(spec, log_path, polls, &q, "Bookmarks", screenW(), screenH())) return false;
    if (!q.sendKey("ret")) return false; // Bookmark This Page, the first item
    if (!try waitLogN(log_path, "browser: bookmarked http://www.moss.test:8080/submit?", 1, "the page was not bookmarked", spec, polls)) return false;
    // Find is a bar of its own, opened from the title row's magnifier:
    // its field takes the keyboard as it opens, and Enter finds.
    if (!try waitLogN(log_path, "gui: action bookmark", 1, "the bookmark event did not reach the app", spec, polls)) return false;
    sleepMs(400);
    const fbar = widgetCenter(readLog(log_path), "findbar") orelse return sfail(spec, log_path, "find the title row's Find glyph");
    if (!clickScanout(&q, fbar[0], fbar[1])) return sfail(spec, log_path, "click the Find glyph");
    if (!try waitLogN(log_path, "gui: widget find-1 at", 1, "the find bar did not open", spec, polls)) return false;
    sleepMs(300);
    if (!q.typeText("submitted") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: found 1", 1, "Find did not report its match (did its field take the keyboard?)", spec, polls)) return false;
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/browser-find.ppm");
    // Escape in it closes the bar.
    if (!q.sendKey("esc")) return false;
    if (!try waitLogN(log_path, "gui: action closefind", 1, "Escape did not close the find bar", spec, polls)) return false;
    // Zoom the page (View > Zoom In, the menu the window publishes) and
    // open the Site panel: the window re-renders with both and neither
    // the page nor the app minds.
    if (!try waitLogN(log_path, "topbar: menu View cx=", 1, "the browser's View menu was not published", spec, polls)) return false;
    const dimmed = std.mem.count(u8, readLog(log_path), "gui: unfocused");
    if (!try openAppMenu(spec, log_path, polls, &q, "View", screenW(), screenH())) return false;
    if (!q.sendKey("ret")) return false; // Zoom In, the first item
    if (!try waitLogN(log_path, "gui: action zoomin", 1, "View > Zoom In did not reach the app", spec, polls)) return false;
    sleepMs(400);
    // The bar's menu has the keys while it is open, and the window whose
    // menu it is stays lit: told it lost focus, it dimmed and lit its
    // whole chrome at every menu opened or crossed (the board, 2026-12-15).
    if (std.mem.count(u8, readLog(log_path), "gui: unfocused") != dimmed) return sfail(spec, log_path, "the window dimmed while its own menu was open");
    // The Site panel by View > Site Information, the menu's last item:
    // at 1.5x and 125% the title row is short, and its Site glyph and
    // the zoom are the optional ones that leave it (the log says
    // `want`/`room`); the menu always has them.
    if (!try openAppMenu(spec, log_path, polls, &q, "View", screenW(), screenH())) return false;
    if (!q.sendKey("end") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "gui: action site", 1, "the Site panel did not open", spec, polls)) return false;
    sleepMs(600);
    _ = q.screendump(check_dir ++ "/browser-site.ppm");
    if (!try openAppMenu(spec, log_path, polls, &q, "View", screenW(), screenH())) return false;
    if (!q.sendKey("end") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "gui: action site", 2, "the Site panel did not close", spec, polls)) return false;
    sleepMs(300);
    // Back to 100% (View > Zoom Out): zoom is the page's, pictures
    // included, and the pictures below are counted at their unzoomed
    // places.
    if (!try openAppMenu(spec, log_path, polls, &q, "View", screenW(), screenH())) return false;
    if (!q.sendKey("down") or !q.sendKey("ret")) return false; // Zoom Out, the second item
    if (!try waitLogN(log_path, "gui: action zoomout", 1, "View > Zoom Out did not reach the app", spec, polls)) return false;
    sleepMs(400);
    // Pictures and a web font: the page fetches four images and a WOFF
    // through its broker and decodes them itself; the solid ones are
    // counted in the screendump, the font by the page's word.
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the images");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const done4 = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    if (!q.typeText("http://www.moss.test:8080/images.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "webpage: font-face loaded: Plex Serif", 1, "the web font did not load", spec, polls)) return false;
    if (!try waitLogN(log_path, "webpage: web face in use: Plex Serif", 1, "the paragraph was not set in the web font", spec, polls)) return false;
    if (!try waitLogN(log_path, "webpage: image /img/prog.jpg 64x48", 1, "the progressive JPEG did not decode", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: images\"", 1, "the images page never loaded", spec, polls)) return false;
    // The pictures are counted once the page has painted them (`load
    // done`, after the title by the whole paint) and the window shows
    // that paint: photographed until it does, a bounded while.
    if (!try waitLogN(log_path, "page t2: load done", done4, "the images page never finished loading", spec, polls)) return false;
    var orange: usize = 0;
    var blue: usize = 0;
    for (0..40) |_| {
        sleepMs(250);
        _ = q.screendump(check_dir ++ "/browser-images.ppm");
        const pics = readPpm(check_dir ++ "/browser-images.ppm") orelse return sfail(spec, log_path, "read the images screendump");
        const r4 = pageRect(readLog(log_path), "t2") orelse return false;
        orange = countRgbIn(pics, r4, 0xff, 0x88, 0x00);
        blue = countRgbIn(pics, r4, 0x22, 0x66, 0xff);
        if (orange >= 2800 and blue >= 2800) break;
    }
    if (orange < 2800 or blue < 2800) {
        var b: [96]u8 = undefined;
        reportFailure(spec.name, std.fmt.bufPrint(&b, "the pictures are not in the page rect (orange {d}, blue {d} of 3072)", .{ orange, blue }) catch "no pictures", log_path);
        return false;
    }
    // A linked stylesheet and the sheet it imports, fetched through the
    // broker: the heading's colour and a swatch come from the link, the
    // paragraph's from the import; nothing is inline.
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the linked page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const done5 = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    if (!q.typeText("http://www.moss.test:8080/linked.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "webpage: sheet loaded: http://www.moss.test:8080/linked.css", 1, "the linked sheet did not load", spec, polls)) return false;
    if (!try waitLogN(log_path, "webpage: sheet loaded: http://www.moss.test:8080/css/imported.css", 1, "the imported sheet did not load", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: linked\"", 1, "the linked page never loaded", spec, polls)) return false;
    // As the pictures: counted once painted. Under load (aarch64,
    // 2026-12-12) the paint took 1065 ms after the title, and the old
    // fixed 900 ms found the page still blank ("swatch 0 of 8000").
    if (!try waitLogN(log_path, "page t2: load done", done5, "the linked page never finished loading", spec, polls)) return false;
    var swatch: usize = 0;
    var imported: usize = 0;
    for (0..40) |_| {
        sleepMs(250);
        _ = q.screendump(check_dir ++ "/browser-linked.ppm");
        const linked = readPpm(check_dir ++ "/browser-linked.ppm") orelse return sfail(spec, log_path, "read the linked screendump");
        const r5 = pageRect(readLog(log_path), "t2") orelse return false;
        swatch = countRgbIn(linked, r5, 0xcc, 0x00, 0x66);
        imported = countRgbIn(linked, r5, 0x00, 0x88, 0x77);
        if (swatch >= 7000 and imported >= 40) break;
    }
    if (swatch < 7000 or imported < 40) {
        var b: [96]u8 = undefined;
        reportFailure(spec.name, std.fmt.bufPrint(&b, "the linked styles did not paint (swatch {d} of 8000, imported {d})", .{ swatch, imported }) catch "no linked styles", log_path);
        return false;
    }
    if (!try browserScroll(spec, log_path, polls, &q, field)) return false;
    if (!try browserBusy(spec, log_path, polls, &q, field)) return false;
    if (!try browserPinned(spec, log_path, polls, &q, field)) return false;
    // A page's localStorage reaches the disk, in the Browser's own
    // folder (its view is state/browser, nothing else of the home):
    // visits.html counts its visits there. Until 2026-12-13 the host was
    // set up after the folder was given and forgot it, so no page's
    // storage was ever kept.
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the visits page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const visits_done = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    if (!q.typeText("http://www.moss.test:8080/visits.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: visits\"", 1, "the visits page never loaded", spec, polls)) return false;
    if (!try waitLogN(log_path, "webhost: storage: kept http://www.moss.test:8080", 1, "the visits page's localStorage was not kept on the disk", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: load done", visits_done, "the visits page never finished loading", spec, polls)) return false;
    if (std.mem.indexOf(u8, readLog(log_path), "webhost: storage: cannot open") != null) return sfail(spec, log_path, "the page storage could not be written in the Browser's folder");
    // The cookie jar (2026-12-19), the window's broker's: a form posts
    // to /login, whose 303 sets an HttpOnly session cookie the next hop
    // carries (the account page says what the server was sent); the
    // page's script sees only what is not HttpOnly, cannot set HttpOnly
    // nor Secure from http, sets one of its own; its fetch of /remember
    // keeps a lasting cookie, and its requests carry them all — but one
    // with `credentials: 'omit'` carries none. A picture from another
    // site ([::1]) tries to set one: third-party, so not kept.
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the sign-in page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    if (!q.typeText("http://www.moss.test:8080/signin.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: account server=[sid=test-session-42] script=[js=set-by-script; keep=yes] fetch=[sid=test-session-42; js=set-by-script; keep=yes] omit=[] enabled=true long=true\"", 1, "the sign-in flow's cookies were not what a browser sends and shows (the account page's title says what it saw)", spec, polls)) return false;
    if (!try waitLogN(log_path, "webhost: cookies: document.cookie on http://www.moss.test:8080 refused: http_only_from_script", 1, "a script set an HttpOnly cookie", spec, polls)) return false;
    if (!try waitLogN(log_path, "webhost: cookies: document.cookie on http://www.moss.test:8080 refused: secure_from_insecure", 1, "an http page's script set a Secure cookie", spec, polls)) return false;
    if (!try waitLogN(log_path, "webhost: cookies: 1 from [::1] not kept (a third-party context)", 1, "a cross-site picture's cookie was not refused as third-party", spec, polls)) return false;
    // A page whose script submits a form from a promise job (a site's
    // entry page: await, fill a hidden field by name, requestSubmit).
    // Until 2026-12-17 the continuation never ran, the field went out
    // empty, and the submit loaded the next page under the running
    // script, whose frames unwound into the new page's engine: the page
    // domain faulted once the page it led to had loaded.
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the entry page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    if (!q.typeText("http://www.moss.test:8080/entry.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "webpage: form submits GET to http://www.moss.test:8080/landed.html?solution=abab&entry=1", 1, "the entry page's script did not submit its form with the value it set", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: landed ?solution=abab&entry=1\"", 1, "the page the entry page led to never ran its script", spec, polls)) return false;
    // The page it led to was loaded from inside the entry page's load,
    // so its engine was set up deep in the stack; its timer runs from
    // the serve loop, above that. A collection during `map` must still
    // find the array map holds (it did not: a fault at 0x12).
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: churned ok\"", 1, "the landed page's timer did not survive its collections (or the page domain died)", spec, polls)) return false;
    if (std.mem.indexOf(u8, readLog(log_path), "page t2: crashed") != null) return sfail(spec, log_path, "the page domain died after a script's form submit");
    // A page built of web components (2026-12-17): a loader inserts a
    // module script; the module imports its style on demand, defines a
    // custom element that renders into a shadow root styled by an
    // adopted constructed sheet, slots the host's children, and sees a
    // click from inside its shadow tree retargeted to the host; a
    // declarative shadow root paints its host. The title says what the
    // script saw; the green host and the blue declarative block are
    // counted in the page's pixels.
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the components page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const comp_done = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    if (!q.typeText("http://www.moss.test:8080/components.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: components upgraded changes=1 slotted=1 fallback=1 retarget=card declared=yes loader=load\"", 1, "the components page's script did not see its element upgrade, its slots fill and its event retargeted", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: load done", comp_done, "the components page never finished loading", spec, polls)) return false;
    var comp_green: usize = 0;
    var comp_blue: usize = 0;
    for (0..40) |_| {
        sleepMs(250);
        _ = q.screendump(check_dir ++ "/browser-components.ppm");
        const shot = readPpm(check_dir ++ "/browser-components.ppm") orelse return sfail(spec, log_path, "read the components screendump");
        const rc = pageRect(readLog(log_path), "t2") orelse return false;
        comp_green = countRgbIn(shot, rc, 34, 170, 68);
        comp_blue = countRgbIn(shot, rc, 17, 102, 238);
        if (comp_green >= 20000 and comp_blue >= 7000) break;
    }
    if (comp_green < 20000 or comp_blue < 7000) {
        var b: [112]u8 = undefined;
        reportFailure(spec.name, std.fmt.bufPrint(&b, "the shadow trees did not paint (host green {d} of ~40000, declarative blue {d} of 8000)", .{ comp_green, comp_blue }) catch "no shadow trees", log_path);
        return false;
    }
    // An infinite feed of web components (2026-12-17): after eight 300 px
    // posts a part the feed's shadow tree slots, which an intersection
    // observer (handed the part by `slotchange`) loads when it comes
    // within 200 px of the viewport: it fetches /feedpart.html, parses
    // and serializes the reply (XMLSerializer) and puts four posts and
    // the next part in its place; another observer asks about the last
    // post. At load neither is in view, and the page must be told so
    // (the old stand-in called every target visible: the feed loaded its
    // next page at once and never another). Wheeled down, the feed loads
    // twice — the second load is the case that never worked, on the
    // fixture with a plain sentinel, and on Reddit's front page, whose
    // partial loader serializes each reply — and the document's
    // `scroll` listener hears the wheel (no scroll event was ever fired).
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the feed page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const feed_done = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    if (!q.typeText("http://www.moss.test:8080/feed.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: load done", feed_done, "the feed page never finished loading", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: feed loads=0 posts=8 far=false replies=0\"", 1, "the feed's observers were not told what is out of view at load (or it loaded more before it was scrolled)", spec, polls)) return false;
    const feed_rect = pageRect(readLog(log_path), "t2") orelse return sfail(spec, log_path, "parse the feed page's rect");
    // A thread's "more replies" (the button at the page's top left): a
    // click fetches a partial through the page's fetch wrapper, which
    // lets it through only once the analytics answer's own header was
    // seen (2026-12-19: only the content type of an answer's headers
    // reached scripts, and every partial was held back for ever).
    if (!clickScanout(&q, feed_rect[0] + 100, feed_rect[1] + 20)) return sfail(spec, log_path, "click the feed page's more-replies button");
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: feed loads=0 posts=8 far=false replies=2\"", 1, "a click's partial was never read (its answer held back by the page's fetch wrapper, or not put in place)", spec, polls)) return false;
    if (!moveScanout(&q, feed_rect[0] + feed_rect[2] / 2, feed_rect[1] + feed_rect[3] / 2)) return false;
    var feed_loaded = false;
    for (0..150) |_| {
        if (!q.sendButton("wheel-down", true) or !q.sendButton("wheel-down", false)) return false;
        sleepMs(100);
        if (std.mem.indexOf(u8, readLog(log_path), "page t2: title \"moss fixture: feed loads=2 posts=16 far=false replies=2 scrolled\"") != null) {
            feed_loaded = true;
            break;
        }
    }
    if (!feed_loaded) return sfail(spec, log_path, "wheeling to the end of the feed did not load its next pages (its part never seen coming into view, its reply not put in place, or no scroll event)");
    // A page's own history is not a load: app.html's script pushes
    // `?step=1` and goes back, and the page reports both URLs. Until
    // 2026-12-14 the window loaded each reported URL it had not seen
    // the page settle on — the app takes one event a tick, so the
    // pushed URL reached the leaf after the page had gone back — and
    // the script ran again, for ever (550 loads a minute). Then Forward
    // and Back step through the document's two entries with the page:
    // popstate each time, and still no load.
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the app page");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    const hist_done = countOccurrences(readLog(log_path), "page t2: load done") + 1;
    if (!q.typeText("http://www.moss.test:8080/app.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: url \"http://www.moss.test:8080/app.html?step=1\"", 1, "the app page's pushState was not reported", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: load done", hist_done, "the app page never finished loading", spec, polls)) return false;
    {
        const loads = countOccurrences(readLog(log_path), "page t2: the leaf loads");
        sleepMs(3000); // the loop's next turn came within a second
        const again = countOccurrences(readLog(log_path), "page t2: the leaf loads") - loads;
        if (again != 0) {
            var b: [96]u8 = undefined;
            reportFailure(spec.name, std.fmt.bufPrint(&b, "the app page was loaded {d} more times after its own pushState and back", .{again}) catch "the app page reloaded", log_path);
            return false;
        }
        const fwd = widgetCenter(readLog(log_path), "forward") orelse return sfail(spec, log_path, "find Forward");
        if (!clickScanout(&q, fwd[0], fwd[1])) return sfail(spec, log_path, "click Forward over the app page's entry");
        if (!try waitLogN(log_path, "webpage: console: app: popstate 1 /app.html?step=1", 1, "Forward did not step the page to its pushed entry", spec, polls)) return false;
        if (!try waitLogN(log_path, "page t2: url \"http://www.moss.test:8080/app.html?step=1\" (traverse 1)", 1, "the page did not report its step forward", spec, polls)) return false;
        sleepMs(500); // the app takes the report; Back is enabled by it
        const back = widgetCenter(readLog(log_path), "back") orelse return sfail(spec, log_path, "find Back");
        if (!clickScanout(&q, back[0], back[1])) return sfail(spec, log_path, "click Back over the app page's entry");
        if (!try waitLogN(log_path, "webpage: console: app: popstate null /app.html", 2, "Back did not step the page to its first entry", spec, polls)) return false;
        if (!try waitLogN(log_path, "page t2: url \"http://www.moss.test:8080/app.html\" (traverse 0)", 2, "the page did not report its step back", spec, polls)) return false;
        sleepMs(1000);
        const stepped = countOccurrences(readLog(log_path), "page t2: the leaf loads") - loads;
        if (stepped != 0) {
            var b: [96]u8 = undefined;
            reportFailure(spec.name, std.fmt.bufPrint(&b, "Forward and Back within the app page loaded it {d} times", .{stepped}) catch "the app page reloaded", log_path);
            return false;
        }
    }
    if (!try webKeysDrive(spec, log_path, polls, &q, field)) return false;
    if (!try webGermanDrive(spec, log_path, polls, &q)) return false;
    // A download: the page reports a resource it will not show, and the
    // window offers it in its own chrome. Nothing is fetched and no
    // dialog opens until Save… there is pressed; then the Save dialog
    // asks where, and the window's broker fetches it beside the window.
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the download");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    if (!q.typeText("http://www.moss.test:8080/notes.download") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: download http://www.moss.test:8080/notes.download", 1, "the page did not report the download", spec, polls)) return false;
    if (!try waitLogN(log_path, "browser: download offered: http://www.moss.test:8080/notes.download", 1, "the window did not offer the download", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: widget save-ot2 at", 1, "the offer's Save button never appeared", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "chooser: save dialog") != 0 or countOccurrences(readLog(log_path), "download d1: started") != 0) {
        reportFailure(spec.name, "a page's download report opened the Save dialog or fetched before Save was pressed", log_path);
        return false;
    }
    if (!try browserSaveOffer(spec, log_path, polls, &q, "moss-notes.txt", 1)) return false;
    if (!try waitLogN(log_path, "browser: saved moss-notes.txt 197", 1, "the download was not saved through the picker", spec, polls)) return false;
    if (!try waitLogN(log_path, "filepicker: staged save committed", 1, "the download's staged save was not committed", spec, polls)) return false;
    // A redirect, then a link: /r1 lands on about.html through two more
    // hops, and its "Back" link (Tab, Enter) goes to index.html — once.
    // Until 2026-09-24 a page reached by a redirect and then navigated
    // by a link reloaded the two forever: the runtime compared the leaf
    // against the URL it had typed, not the one the app adopted.
    sleepMs(800); // the Save dialog is closing; the field must have the focus before the typing
    // A triple-click on the address field selects its whole line, so the
    // typing replaces it (the second click alone selects a word).
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field for the redirect");
    sleepMs(300);
    if (!clickScanout(&q, field[0], field[1]) or !clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field again");
    if (!try waitLogN(log_path, "click 3 selected 0..", 1, "the triple-click did not select the address line", spec, polls)) return false;
    const about_urls = countOccurrences(readLog(log_path), "page t2: url \"http://www.moss.test:8080/about.html\"") + 1;
    if (!q.typeText("http://www.moss.test:8080/r1") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: url \"http://www.moss.test:8080/about.html\"", about_urls, "the redirect did not land on about.html", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: title \"moss fixture: about\"", 1, "the about page never loaded", spec, polls)) return false;
    sleepMs(500);
    const r6 = pageRect(readLog(log_path), "t2") orelse return false;
    if (!clickScanout(&q, r6[0] + r6[2] / 2, r6[1] + r6[3] - 20)) return sfail(spec, log_path, "click into the about page");
    sleepMs(200);
    if (!q.sendKey("tab")) return false;
    if (!try waitLogN(log_path, "webpage: focus link at", 1, "Tab did not focus the Back link", spec, polls)) return false;
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t2: url \"http://www.moss.test:8080/index.html\"", 1, "the Back link did not navigate", spec, polls)) return false;
    const urls_after_link = countOccurrences(readLog(log_path), "page t2: url \"");
    sleepMs(3000); // the old loop's next turn came 20 ms after the load
    if (countOccurrences(readLog(log_path), "page t2: url \"") != urls_after_link) {
        reportFailure(spec.name, "the page kept reloading after the link", log_path);
        return false;
    }
    if (!try browserHttpsFirst(spec, log_path, polls, &q, field)) return false;
    // Bytes, a name from the network, the download limit and a notice
    // (three downloads, d2 to d4, before the slow ones). The first tab
    // is shown and offers huge.bin, and the second is shown again; then
    // short-s (384 KB from the slow fixture, nine and a half seconds)
    // starts, and the first tab's offer is saved at once, so its Save
    // dialog is in front of the window while short-s runs, and short-s
    // ends there: the window was not in front, so the browser posts a
    // notice, stamped by the notice service as the browser's. (The
    // dialog was first opened after a second offer was typed, and under
    // three drills at once short-s had ended before it came, 2026-12-13.)
    // The huge offer's address names a file "%2e%2e%2f.huge%01%0a.bin": the
    // dialog offers it made safe, "_.huge.bin" (no separator, no
    // leading dot, no control character). Its site says 4 GB and a
    // byte, past a download's limit: refused at the head with the
    // sentence, and its staging file goes. (A page's look at it offers
    // it although it is over the page's 24 MB cap.) Then bytes.bin,
    // four 64 KiB parts of bytes that are not text, cut wherever a part
    // ends, is saved whole with the window in front: its digest is the
    // fixture's, and the session's checker reads the same off the disk.
    {
        const tabs_before = countOccurrences(readLog(log_path), "gui: action tabs");
        const first = tabCenter(readLog(log_path), "tabs", 0) orelse return sfail(spec, log_path, "find the first tab");
        if (!clickScanout(&q, first[0], first[1])) return sfail(spec, log_path, "click the first tab");
        if (!try waitLogN(log_path, "gui: action tabs", tabs_before + 1, "the window did not show the first tab", spec, polls)) return false;
        sleepMs(300); // the switch's re-render settles before the address field is clicked
        if (!try browserOfferIn(spec, log_path, polls, &q, field, "http://www.moss.test:8081/%2e%2e%2f.huge%01%0a.bin", "t1")) return false;
        const second = tabCenter(readLog(log_path), "tabs", 1) orelse return sfail(spec, log_path, "find the second tab");
        if (!clickScanout(&q, second[0], second[1])) return sfail(spec, log_path, "click the second tab");
        if (!try waitLogN(log_path, "gui: action tabs", tabs_before + 2, "the window did not show the second tab again", spec, polls)) return false;
        sleepMs(300);
    }
    if (!try browserOffer(spec, log_path, polls, &q, field, "http://www.moss.test:8081/short-s.txt")) return false;
    if (!try browserSaveOffer(spec, log_path, polls, &q, "short-s.txt", 2)) return false;
    if (!try waitLogN(log_path, "download d2: saving as short-s.txt, 393216 bytes coming", 1, "short-s did not begin to download", spec, polls)) return false;
    {
        if (!try waitLogN(log_path, "gui: widget save-ot1 at", 1, "the first tab's offer was not laid out", spec, polls)) return false;
        const save = widgetCenter(readLog(log_path), "save-ot1") orelse return sfail(spec, log_path, "find the huge offer's Save button");
        if (!clickScanout(&q, save[0], save[1])) return sfail(spec, log_path, "click Save on the huge offer");
        if (!try waitLogN(log_path, "chooser: save dialog", 3, "the Save dialog did not open for the huge download", spec, polls)) return false;
        if (!try waitLogN(log_path, "chooser: save dialog offering \"_.huge.bin\"", 1, "the Save dialog did not offer the network's name made safe", spec, polls)) return false;
        // short-s ends while the dialog is in front: a notice.
        if (!try waitLogN(log_path, "download d2: saved: Saved as short-s.txt.", 1, "short-s did not finish behind the dialog", spec, polls)) return false;
        if (!try waitLogN(log_path, "browser: notice #", 1, "the browser posted no notice for a download that ended out of sight", spec, polls)) return false;
        const content = readLog(log_path);
        const at = std.mem.indexOf(u8, content, "browser: notice #") orelse return false;
        if (!std.mem.startsWith(u8, content[at..], "browser: notice #") or std.mem.indexOf(u8, content[at..@min(content.len, at + 120)], " for short-s.txt (saved, out of sight)") == null) return sfail(spec, log_path, "the browser's notice was not short-s's");
        const nid = idAfter(content[at..], "browser: notice #") orelse return sfail(spec, log_path, "parse the browser's notice id");
        var nb: [64]u8 = undefined;
        if (!try waitLogN(log_path, std.fmt.bufPrint(&nb, "noticesvc: #{d} from browser (normal", .{nid}) catch unreachable, 1, "the notice service did not stamp the download's notice as the browser's", spec, polls)) return false;
        // Name the huge one: refused at its head, nothing kept.
        if (!q.chord("meta_l", "a") or !q.typeText("huge.bin") or !q.sendKey("ret")) return false;
        if (!try waitLogN(log_path, "browser: download not saved: Not saved: the file is larger than the browser downloads (4 GB).", 1, "a download past the limit was not refused with its sentence", spec, polls)) return false;
        if (!try waitLogN(log_path, "filepicker: staged save abandoned (asked)", 1, "the refused download's staging file was not removed", spec, polls)) return false;
        // Its tab was not the one showing: a notice too. The two banners
        // stand over the window's title row (the address field among
        // it) for their five seconds; the drill clicks there next, so it
        // waits them out.
        if (!try waitLogN(log_path, "browser: notice #", 2, "the browser posted no notice for a download whose tab was not showing", spec, polls)) return false;
        const after = readLog(log_path);
        const second = std.mem.lastIndexOf(u8, after, "browser: notice #") orelse return false;
        if (std.mem.indexOf(u8, after[second..@min(after.len, second + 120)], " for huge.bin (failed, out of sight)") == null) return sfail(spec, log_path, "the browser's second notice was not huge.bin's");
        const hid = idAfter(after[second..], "browser: notice #") orelse return sfail(spec, log_path, "parse the second notice's id");
        var hb: [48]u8 = undefined;
        if (!try waitLogN(log_path, std.fmt.bufPrint(&hb, "topbar: banner #{d} hidden", .{nid}) catch unreachable, 1, "short-s's banner did not go", spec, polls)) return false;
        if (!try waitLogN(log_path, std.fmt.bufPrint(&hb, "topbar: banner #{d} hidden", .{hid}) catch unreachable, 1, "huge.bin's banner did not go", spec, polls)) return false;
    }
    if (!try browserOffer(spec, log_path, polls, &q, field, "http://www.moss.test:8080/bytes.bin")) return false;
    if (!try browserSaveOffer(spec, log_path, polls, &q, "bytes.bin", 4)) return false;
    if (!try waitLogN(log_path, "filepicker: staged save begun (bytes)", 4, "the download was not staged as bytes", spec, polls)) return false;
    if (!try waitLogN(log_path, "browser: saved bytes.bin 245760", 1, "bytes.bin was not saved", spec, polls)) return false;
    const bytes_want = fixtureDigest("boot/web/bytes.bin", 60) orelse return sfail(spec, log_path, "read the fixture boot/web/bytes.bin");
    if (!try logDigestIs(spec, log_path, "saved as bytes.bin, 245760 bytes, sha256 ", &bytes_want)) return false;
    if (std.mem.indexOf(u8, readLog(log_path), " for bytes.bin (saved, out of sight)") != null) return sfail(spec, log_path, "a download saved with the window in front posted a notice");
    // Downloads beside the window. slow-a (the slow fixture, 40 KB/s)
    // runs while the window switches tabs; slow-b and slow-c join it;
    // a fourth is refused at the bound of three; slow-a is cancelled,
    // which frees a place for dl-big.txt (316 KB of UTF-8 in five
    // parts), whose bytes are checked by their digest and, by the
    // session's checker, on the disk.
    if (!try browserOffer(spec, log_path, polls, &q, field, "http://www.moss.test:8081/slow-a.txt")) return false;
    if (!try browserSaveOffer(spec, log_path, polls, &q, "slow-a.txt", 5)) return false;
    if (!try waitLogN(log_path, "download d5: saving as slow-a.txt, 8388608 bytes coming", 1, "slow-a did not begin to download", spec, polls)) return false;
    if (!try waitLogN(log_path, "download d5 progress: ", 1, "slow-a's progress was not logged", spec, polls)) return false;
    // The window is live while it runs: the first tab is shown and the
    // second again, and slow-a goes on meanwhile.
    {
        const tabs_before = countOccurrences(readLog(log_path), "gui: action tabs");
        const first = tabCenter(readLog(log_path), "tabs", 0) orelse return sfail(spec, log_path, "find the first tab");
        if (!clickScanout(&q, first[0], first[1])) return sfail(spec, log_path, "click the first tab");
        if (!try waitLogN(log_path, "gui: action tabs", tabs_before + 1, "the window did not switch tabs while slow-a ran", spec, polls)) return false;
        const progress = countOccurrences(readLog(log_path), "download d5 progress: ");
        if (!try waitLogN(log_path, "download d5 progress: ", progress + 1, "slow-a stopped while the window switched tabs", spec, polls)) return false;
        const second = tabCenter(readLog(log_path), "tabs", 1) orelse return sfail(spec, log_path, "find the second tab");
        if (!clickScanout(&q, second[0], second[1])) return sfail(spec, log_path, "click the second tab");
        if (!try waitLogN(log_path, "gui: action tabs", tabs_before + 2, "the window did not switch back while slow-a ran", spec, polls)) return false;
        sleepMs(300); // the switch's re-render settles before the address field is clicked
    }
    if (!try browserOffer(spec, log_path, polls, &q, field, "http://www.moss.test:8081/slow-b.txt")) return false;
    if (!try browserSaveOffer(spec, log_path, polls, &q, "slow-b.txt", 6)) return false;
    if (!try waitLogN(log_path, "download d6 progress: ", 1, "slow-b did not run beside slow-a", spec, polls)) return false;
    if (!try browserOffer(spec, log_path, polls, &q, field, "http://www.moss.test:8081/slow-c.txt")) return false;
    if (!try browserSaveOffer(spec, log_path, polls, &q, "slow-c.txt", 7)) return false;
    if (!try waitLogN(log_path, "download d7 progress: ", 1, "slow-c did not run beside the other two", spec, polls)) return false;
    // A fourth while three run: refused in a sentence, no dialog.
    if (!try browserOffer(spec, log_path, polls, &q, field, "http://www.moss.test:8080/dl-big.txt")) return false;
    {
        const save = widgetCenter(readLog(log_path), "save-ot2") orelse return sfail(spec, log_path, "find the fourth offer's Save button");
        if (!clickScanout(&q, save[0], save[1])) return sfail(spec, log_path, "click Save on the fourth offer");
        if (!try waitLogN(log_path, "browser: download refused: Three downloads are running; wait for one, or cancel one.", 1, "a fourth download was not refused at the bound", spec, polls)) return false;
        if (countOccurrences(readLog(log_path), "chooser: save dialog") != 7) {
            reportFailure(spec.name, "the refused download opened the Save dialog", log_path);
            return false;
        }
    }
    // Cancel slow-a: its staging file goes, and nothing is saved under
    // its name (the checker looks below).
    {
        const cancel = widgetCenter(readLog(log_path), "cancel-d5") orelse return sfail(spec, log_path, "find slow-a's Cancel button");
        if (!clickScanout(&q, cancel[0], cancel[1])) return sfail(spec, log_path, "click slow-a's Cancel");
        if (!try waitLogN(log_path, "browser: download slow-a.txt cancelled", 1, "slow-a was not cancelled", spec, polls)) return false;
        if (!try waitLogN(log_path, "filepicker: staged save abandoned (asked)", 2, "slow-a's staging file was not removed", spec, polls)) return false;
    }
    // With a place free, the waiting offer is saved (it is still the
    // top row: offers come first); its digest is the fixture's
    // (utf8.txt sent 80 times over).
    if (!try waitLogN(log_path, "gui: action cancel-d5", 1, "the cancel's re-render was not committed", spec, polls)) return false;
    if (!try browserSaveOffer(spec, log_path, polls, &q, "dl-big.txt", 8)) return false;
    if (!try waitLogN(log_path, "browser: saved dl-big.txt 323840", 1, "dl-big.txt was not saved", spec, polls)) return false;
    {
        const want = fixtureDigest("boot/web/utf8.txt", 80) orelse return sfail(spec, log_path, "read the fixture boot/web/utf8.txt");
        if (!try logDigestIs(spec, log_path, "saved as dl-big.txt, 323840 bytes, sha256 ", &want)) return false;
    }
    if (!try waitLogN(log_path, "dlcheck: dl-big.txt 323840 bytes, 80 copies of the fixture", 1, "the checker did not find dl-big.txt whole on the disk", spec, polls)) return false;
    if (!try waitLogN(log_path, "dlcheck: slow-a.txt absent after its cancel", 1, "the cancelled slow-a left a file under its name", spec, polls)) return false;
    {
        var cb: [128]u8 = undefined;
        if (!try waitLogN(log_path, std.fmt.bufPrint(&cb, "dlcheck: bytes.bin 245760 bytes, sha256 {s}", .{&bytes_want}) catch unreachable, 1, "the checker did not find bytes.bin whole on the disk", spec, polls)) return false;
    }
    if (!try waitLogN(log_path, "dlcheck: huge.bin absent after its refusal", 1, "the refused huge.bin left a file under its name", spec, polls)) return false;
    // Close the second tab by its close glyph in the tab bar: its page
    // domain is reaped with its leaf. The two downloads it started go
    // on: they are the window's.
    const closetab = tabClose(readLog(log_path), "tabs", 1) orelse return sfail(spec, log_path, "find the second tab's close glyph");
    if (!clickScanout(&q, closetab[0], closetab[1])) return sfail(spec, log_path, "click the second tab's close glyph");
    if (!try waitLogN(log_path, "page t2: reaped", 1, "closing the tab did not reap its page", spec, polls)) return false;
    {
        const progress = countOccurrences(readLog(log_path), "download d6 progress: ");
        if (!try waitLogN(log_path, "download d6 progress: ", progress + 1, "closing the tab stopped its download", spec, polls)) return false;
    }
    sleepMs(300);
    if (!try browserTabsMaximized(spec, log_path, polls, &q)) return false;
    if (!try browserMaximizedBusy(spec, log_path, polls, &q)) return false;
    if (!try browserManyTabs(spec, log_path, polls, &q)) return false;
    // The session's two network checkers (scripts/netcheck.msh), asking
    // the fixture beside each other and the Browser: each request read
    // as written and each answer its own. Until 2026-12-11 a session's
    // programs shared one network view and its one buffer, and the
    // Browser's TLS records went out on Software Update's connection.
    if (!try waitLogN(log_path, "netcheck: verdict: ", 2, "the session's network checkers never finished", spec, polls)) return false;
    if (std.mem.indexOf(u8, readLog(log_path), "netcheck: verdict: FAIL")) |_| {
        reportFailure(spec.name, "a network checker's request or answer was another program's", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "netcheck: verdict: 40 requests, each answered with its own nonce", 2, "the session's network checkers did not both finish clean", spec, polls)) return false;
    // Quit through the window's close dot, then log out.
    const c = parseDot(readLog(log_path), "close=") orelse {
        reportFailure(spec.name, "could not find the close dot", log_path);
        return false;
    };
    if (!clickScanout(&q, c[0], c[1])) return sfail(spec, log_path, "click close");
    if (!try waitLogN(log_path, "browser: closed tabs=1", 1, "the browser never closed", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t1: reaped", 1, "the window's exit did not reap its page", spec, polls)) return false;
    // Closing the window cancelled the two still running, and their
    // staging files went: nothing slow was ever saved.
    if (!try waitLogN(log_path, "download d6: cancelled: ", 1, "closing the browser did not cancel slow-b", spec, polls)) return false;
    if (!try waitLogN(log_path, "download d7: cancelled: ", 1, "closing the browser did not cancel slow-c", spec, polls)) return false;
    if (!try waitLogN(log_path, "dlcheck: 0 staging files left, 0 slow files saved", 1, "the downloads left a staging file or a slow file in the home", spec, polls)) return false;
    // What the Browser keeps is in its folder, read from outside it.
    {
        const tag = "dlcheck: the browser's folder holds ";
        if (!try waitLogN(log_path, tag, 1, "the checker did not list the Browser's folder", spec, polls)) return false;
        const log = readLog(log_path);
        const at = std.mem.indexOf(u8, log, tag).? + tag.len;
        const end = std.mem.indexOfScalarPos(u8, log, at, '\n') orelse log.len;
        const held = log[at..end];
        for ([_][]const u8{ "bookmarks.msh", "history.msh", "storage", "cookies.dat" }) |name| {
            if (std.mem.indexOf(u8, held, name) == null) return sfail(spec, log_path, "the Browser's folder lacks its bookmarks, history, page storage or cookies");
        }
    }
    // Web again: the lasting cookie is read back from cookies.dat, the
    // session ones went with the window that had them.
    sleepMs(300);
    {
        const fields = countOccurrences(readLog(log_path), "gui: widget url-t1 at");
        if (!clickScanout(&q, pill[0], pill[1])) return sfail(spec, log_path, "click the Web pill again");
        if (!try waitLogN(log_path, "dock: activate browser", 2, "the Web pill did not launch the browser again", spec, polls)) return false;
        if (!try waitLogN(log_path, "gui: widget url-t1 at", fields + 1, "the reopened window's address field never appeared", spec, polls)) return false;
        sleepMs(500);
        const f = widgetCenter(readLog(log_path), "url-t1") orelse return false;
        if (!clickScanout(&q, f[0], f[1])) return sfail(spec, log_path, "click the reopened window's address field");
        sleepMs(200);
        if (!q.typeText("http://www.moss.test:8080/account") or !q.sendKey("ret")) return false;
        if (!try waitLogN(log_path, "webhost: cookies: 1 kept from the last session", 1, "the lasting cookie was not read back from the Browser's folder", spec, polls)) return false;
        if (!try waitLogN(log_path, "page t1: title \"moss fixture: account server=[keep=yes]", 1, "after a restart the server was not sent the lasting cookie alone", spec, polls)) return false;
        const c2 = parseDot(readLog(log_path), "close=") orelse return sfail(spec, log_path, "could not find the close dot again");
        if (!clickScanout(&q, c2[0], c2[1])) return sfail(spec, log_path, "click close again");
        if (!try waitLogN(log_path, "browser: closed tabs=1", 2, "the reopened browser never closed", spec, polls)) return false;
    }
    sleepMs(300);
    return try desktopLogout(spec, log_path, polls, &q);
}

/// Type into the browser's address field: a click (which selects it all,
/// `focus_select`, or keeps the caret where it is when it already has
/// the focus), everything selected, then the text.
fn webbarType(spec: Spec, log_path: []const u8, q: *Qmp, field: [2]u32, text: []const u8) bool {
    if (!clickScanout(q, field[0], field[1])) return sfail(spec, log_path, "click the address field");
    sleepMs(250);
    if (!q.chord("meta_l", "a")) return sfail(spec, log_path, "select the address");
    sleepMs(50);
    if (!q.typeText(text)) return sfail(spec, log_path, "type into the address field");
    return true;
}

/// A control of the browser's Settings pane, wheeled into view: the
/// pane is wheeled to its top, then down a notch at a time until the
/// control's logged centre is inside the window, below the title row
/// and above the line under the page (a control scrolled out of the
/// pane is logged at its edge). Its centre, or null.
fn webbarReveal(q: *Qmp, log_path: []const u8, id: []const u8) ?[2]u32 {
    const log = readLog(log_path);
    const at = std.mem.lastIndexOf(u8, log, "[browser] gui: placed y=") orelse return null;
    const line = log[at .. std.mem.indexOfScalarPos(u8, log, at, '\n') orelse log.len];
    const wy = parseAfter(line, "y=") orelse return null;
    const wh = parseAfter(line, " h=") orelse return null;
    const wx = parseAfter(line, " x=") orelse return null;
    const site = widgetCenter(log, "site") orelse return null;
    const top = site[1] + 50;
    const bottom = wy + wh - 70;
    if (!moveScanout(q, wx + 30, bottom - 40)) return null;
    for (0..30) |_| {
        if (!q.sendButton("wheel-up", true) or !q.sendButton("wheel-up", false)) return null;
        sleepMs(20);
    }
    sleepMs(500);
    for (0..40) |_| {
        // A place read while a notch was still being drawn is stale:
        // the same place twice, half a second apart, is where it is.
        if (widgetCenter(readLog(log_path), id)) |w| if (w[1] > top and w[1] < bottom) {
            sleepMs(500);
            const again = widgetCenter(readLog(log_path), id) orelse return null;
            if (again[0] == w[0] and again[1] == w[1]) return w;
            continue;
        };
        const scrolled = countOccurrences(readLog(log_path), "[browser] gui: wheel scrolled");
        if (!q.sendButton("wheel-down", true) or !q.sendButton("wheel-down", false)) return null;
        var waited: u32 = 0;
        while (countOccurrences(readLog(log_path), "[browser] gui: wheel scrolled") == scrolled and waited < 3000) : (waited += 100) sleepMs(100);
        sleepMs(300);
    }
    return null;
}

/// The address bar drill (`webbar`, the browser's kernel and profile):
/// the address shown from its start with who it talks to standing out,
/// the cue for each kind of address, suggestions from the history as
/// the address is typed (inline completion, the arrows, a click,
/// Escape), the rule for what is a search, the browser's Settings
/// (engines preset and custom, a keyword, HTTPS mode, scripts, clearing
/// the history and the site storage) and the known-bad sites' warning.
fn webbarDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!try desktopSignIn(spec, log_path, polls, &q, "alice", "alice-pass")) return false;
    if (!try waitLogN(log_path, "topbar: ready", 1, "the desktop top bar never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: ready", 1, "the desktop dock never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "webfix: serving https", 1, "the TLS fixture never came up", spec, polls)) return false;
    const pill = try waitDockItem(spec, log_path, polls, 5, 1, "could not parse the dock's Web pill") orelse return false;
    if (!clickScanout(&q, pill[0], pill[1])) return sfail(spec, log_path, "click the Web pill");
    if (!try waitLogN(log_path, "gui: widget url-t1 at", 1, "the first tab's address field never appeared", spec, polls)) return false;
    sleepMs(500);
    var field = widgetCenter(readLog(log_path), "url-t1") orelse return sfail(spec, log_path, "find the address field");

    // Two pages, for the history: the TLS front page and the form.
    if (!webbarType(spec, log_path, &q, field, "https://www.moss.test:8443/") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t1: load done", 1, "the front page did not load", spec, polls)) return false;
    if (!try waitLogN(log_path, "browser: t1 is www.moss.test (moss.test, secure)", 1, "the window did not say who the secure page is", spec, polls)) return false;
    // At rest (the focus on the page), the address from its start, the
    // registrable domain marked: "https://www." is 12 bytes.
    {
        const r = pageRect(readLog(log_path), "t1") orelse return sfail(spec, log_path, "the front page's rect");
        if (!clickScanout(&q, r[0] + r[2] / 2, r[1] + r[3] - 20)) return sfail(spec, log_path, "click into the page");
        if (!try waitLogN(log_path, "gui: field url-t1 at rest: https://www.moss.test:8443/ (strong 12..21)", 1, "the address at rest is not its start with moss.test marked", spec, polls)) return false;
    }
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "http://www.moss.test:8080/form.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t1: title \"moss fixture: form\"", 1, "the form page did not load", spec, polls)) return false;
    if (!try waitLogN(log_path, "browser: t1 is www.moss.test (moss.test, insecure)", 1, "the window did not call the http page insecure", spec, polls)) return false;
    // A long address at rest: its start, not its tail.
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "http://www.moss.test:8080/submit?name=a-long-name-that-goes-on-and-on-past-the-field&agree=yes&colour=green&go=Send") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t1: title \"moss fixture: submitted\"", 1, "the long address did not load", spec, polls)) return false;
    {
        const r = pageRect(readLog(log_path), "t1") orelse return false;
        if (!clickScanout(&q, r[0] + r[2] / 2, r[1] + r[3] - 20)) return sfail(spec, log_path, "click into the page");
        if (!try waitLogN(log_path, "gui: field url-t1 at rest: http://www.moss.test:8080/submit?name=a-long-name", 1, "the long address at rest is not shown from its start", spec, polls)) return false;
        sleepMs(300);
        _ = q.screendump(check_dir ++ "/webbar-long-at-rest.ppm");
    }
    // A user name before the host is not shown as the host.
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "http://bank.example@www.moss.test:8080/about.html") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "user name bank.example hidden", 1, "the user name before the host was not called out", spec, polls)) return false;
    {
        sleepMs(300);
        const r = pageRect(readLog(log_path), "t1") orelse return false;
        if (!clickScanout(&q, r[0] + r[2] / 2, r[1] + r[3] - 20)) return sfail(spec, log_path, "click into the page");
    }
    if (!try waitLogN(log_path, "gui: field url-t1 at rest: http://www.moss.test:8080/about.html", 1, "the user name was shown at rest", spec, polls)) return false;
    // Punycode: a Latin name is shown as it reads; an all-Cyrillic one
    // (the reader's locale is Latin) stays ASCII. Neither resolves; the
    // address is what is shown.
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "http://xn--bcher-kva.moss.test:8080/") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: t1 is b\u{fc}cher.moss.test (moss.test, insecure, unicode)", 1, "a Latin IDN was not shown decoded", spec, polls)) return false;
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "http://xn--80ak6aa92e.moss.test:8080/") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: t1 is xn--80ak6aa92e.moss.test (moss.test, insecure, ascii)", 1, "a Cyrillic look-alike was not kept in its ASCII form", spec, polls)) return false;
    sleepMs(500);

    // Suggestions: the history's pages as the address is typed. "www.mo"
    // completes inline to the front page's host, and Enter goes there.
    // The focus in the page first, so the click gives the address the
    // focus: it selects it all, and the typing replaces it.
    {
        const r = pageRect(readLog(log_path), "t1") orelse return false;
        if (!clickScanout(&q, r[0] + r[2] / 2, r[1] + r[3] - 20)) return sfail(spec, log_path, "click into the page");
        sleepMs(400);
    }
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    const selected = countOccurrences(readLog(log_path), "gui: field url-t1 selected on focus");
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the address field");
    if (!try waitLogN(log_path, "gui: field url-t1 selected on focus", selected + 1, "a click on the address did not select it all", spec, polls)) return false;
    sleepMs(200);
    if (!q.typeText("www.mo")) return false;
    if (!try waitLogN(log_path, "gui: field url-t1 completes 6+", 1, "the address was not completed inline", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: list omni ", 1, "the suggestions were not shown", spec, polls)) return false;
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/webbar-suggestions.ppm");
    const loads = countOccurrences(readLog(log_path), "page t1: load done");
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: completed to http", 1, "Enter did not take the completion", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t1: load done", loads + 1, "the completed address did not load", spec, polls)) return false;
    // The arrows: "form" is a word (a search, and the intranet name
    // beside it), then the form page by its path and title; Down three
    // times and Enter goes to it.
    sleepMs(500);
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "form")) return false;
    if (!try waitLogN(log_path, "gui: action url-t1", 1, "typing did not reach the browser", spec, polls)) return false;
    sleepMs(400);
    for (0..3) |_| {
        if (!q.sendKey("down")) return false;
        sleepMs(150);
    }
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: suggestion s2 taken: http://www.moss.test:8080/form.html", 1, "the third row (the form page) was not taken", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t1: title \"moss fixture: form\"", 2, "the suggestion's page did not load", spec, polls)) return false;
    // Escape puts the page's URL back.
    sleepMs(400);
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "abc")) return false;
    sleepMs(300);
    const put_back = countOccurrences(readLog(log_path), "gui: field url-t1 put back");
    if (!q.sendKey("esc")) return false;
    if (!try waitLogN(log_path, "gui: field url-t1 put back", put_back + 1, "Escape did not put the page's URL back", spec, polls)) return false;
    // A click on a row goes (one click: the rows are choices).
    sleepMs(300);
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    const listed = countOccurrences(readLog(log_path), "gui: list omni ");
    if (!webbarType(spec, log_path, &q, field, "moss")) return false;
    if (!try waitLogN(log_path, "gui: list omni ", listed + 1, "the suggestions for a word were not shown", spec, polls)) return false;
    sleepMs(400);
    {
        const g = parseListGeom(readLog(log_path), "omni") orelse return sfail(spec, log_path, "the suggestions' geometry");
        // Row 0 searches, row 1 is the intranet name, row 2 a page.
        if (!clickScanout(&q, g[0], g[1] + g[2] * 2 + g[2] / 2)) return sfail(spec, log_path, "click a suggestion");
        if (!try waitLogN(log_path, "browser: suggestion s2 taken: ", 1, "a click on a suggestion did not go", spec, polls)) return false;
    }
    sleepMs(800);

    // Settings, from the File menu: a preset engine, then one of the
    // drill's own (the TLS fixture's /search, keyword fx), the HTTPS
    // mode, scripts, the site storage.
    if (!try waitLogN(log_path, "topbar: menu File cx=", 1, "the browser's File menu was not published", spec, polls)) return false;
    if (!try openAppMenu(spec, log_path, polls, &q, "File", screenW(), screenH())) return false;
    if (!q.sendKey("end") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: settings shown", 1, "File > Settings did not show the settings", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: list engines ", 1, "the engines were not listed", spec, polls)) return false;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/webbar-settings.ppm");
    {
        const g = parseListGeom(readLog(log_path), "engines") orelse return sfail(spec, log_path, "the engines' geometry");
        if (!clickScanout(&q, g[0], g[1] + g[2] / 2)) return sfail(spec, log_path, "click Kagi");
        if (!try waitLogN(log_path, "browser: search engine is Kagi", 1, "a click on Kagi did not make it the engine", spec, polls)) return false;
    }
    // The form under the list, by the keyboard: Tab from the list (the
    // focus scrolls the pane to it) to the name, the keyword and the
    // query URL; Enter in the last adds it.
    for ([_][]const u8{ "Fixture", "fx", "https://www.moss.test:8443/search?q=%s" }) |text| {
        if (!q.sendKey("tab")) return false;
        sleepMs(250);
        if (!q.typeText(text)) return false;
        sleepMs(100);
    }
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: search engine Fixture added and made the default", 1, "the custom engine was not added", spec, polls)) return false;
    sleepMs(400);
    // The rest is further down the pane: each wheeled into view.
    for ([_][2][]const u8{ .{ "https-strict", "browser: HTTPS mode is strict" }, .{ "https-upgrade", "browser: HTTPS mode is upgrade" }, .{ "scripts-default", "browser: scripts off by default" }, .{ "scripts-default", "browser: scripts on by default" }, .{ "clear-storage", "browser: site storage cleared (" }, .{ "cookies-block-all", "webhost: cookies: third-party cookies: block-all" }, .{ "cookies-block-third", "webhost: cookies: third-party cookies: block-third-party" }, .{ "clear-cookies", "browser: cookies cleared (" } }) |bl| {
        const w = webbarReveal(&q, log_path, bl[0]) orelse return sfail(spec, log_path, "wheel a settings control into view");
        if (!clickScanout(&q, w[0], w[1])) return false;
        if (!try waitLogN(log_path, bl[1], 1, "a setting did not take effect", spec, polls)) return false;
        sleepMs(400);
    }
    if (!try openAppMenu(spec, log_path, polls, &q, "File", screenW(), screenH())) return false;
    if (!q.sendKey("end") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: settings closed", 1, "File > Close Settings did not close them", spec, polls)) return false;
    sleepMs(500);
    // Words search with the engine; a keyword picks one.
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "moss rocks") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: search Fixture for moss rocks", 1, "words did not search with the chosen engine", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t1: title \"moss fixture: search q=moss+rocks\"", 1, "the engine's page did not get the words", spec, polls)) return false;
    sleepMs(400);
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "fx garden moss") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: search Fixture (keyword fx) for garden moss", 1, "a keyword did not search with its engine", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t1: title \"moss fixture: search q=garden+moss\"", 1, "the keyword's search did not load", spec, polls)) return false;
    sleepMs(400);
    _ = q.screendump(check_dir ++ "/webbar-title.ppm");

    // Clear the history: no page is suggested any more.
    if (!try openAppMenu(spec, log_path, polls, &q, "File", screenW(), screenH())) return false;
    if (!q.sendKey("end") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: settings shown", 2, "the settings did not show again", spec, polls)) return false;
    sleepMs(500);
    {
        const w = webbarReveal(&q, log_path, "clear-history") orelse return sfail(spec, log_path, "wheel Clear History into view");
        if (!clickScanout(&q, w[0], w[1])) return false;
        if (!try waitLogN(log_path, "browser: history cleared (", 1, "Clear History did not clear it", spec, polls)) return false;
    }
    if (!try openAppMenu(spec, log_path, polls, &q, "File", screenW(), screenH())) return false;
    if (!q.sendKey("end") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: settings closed", 2, "the settings did not close again", spec, polls)) return false;
    sleepMs(500);
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "www.mo")) return false;
    if (!waitListCount(spec, log_path, polls, "omni", 1)) return sfail(spec, log_path, "after Clear History pages were still suggested");
    const put_back2 = countOccurrences(readLog(log_path), "gui: field url-t1 put back");
    if (!q.sendKey("esc")) return false;
    if (!try waitLogN(log_path, "gui: field url-t1 put back", put_back2 + 1, "Escape did not put the URL back", spec, polls)) return false;
    sleepMs(400);

    // The known-bad sites seam: a name on the test list is held at the
    // warning; Go Back stays, Continue loads it.
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "http://phish.moss.test:8080/") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: phish.moss.test is listed (phishing", 1, "the listed name was not held at the warning", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: widget warn-back at", 1, "the warning was not shown", spec, polls)) return false;
    sleepMs(400);
    _ = q.screendump(check_dir ++ "/webbar-warning.ppm");
    if (countOccurrences(readLog(log_path), "page t1: url \"http://phish.moss.test") != 0) return sfail(spec, log_path, "the listed page was loaded before the warning was answered");
    {
        const w = widgetCenter(readLog(log_path), "warn-back") orelse return false;
        if (!clickScanout(&q, w[0], w[1])) return false;
        if (!try waitLogN(log_path, "browser: stayed away from phish.moss.test", 1, "Go Back did not stay away", spec, polls)) return false;
    }
    sleepMs(400);
    field = widgetCenter(readLog(log_path), "url-t1") orelse return false;
    if (!webbarType(spec, log_path, &q, field, "http://phish.moss.test:8080/") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "browser: phish.moss.test is listed (phishing", 2, "the listed name was not held the second time", spec, polls)) return false;
    sleepMs(400);
    {
        const w = widgetCenter(readLog(log_path), "warn-go") orelse return sfail(spec, log_path, "find Continue");
        if (!clickScanout(&q, w[0], w[1])) return false;
        if (!try waitLogN(log_path, "browser: continuing to phish.moss.test past the warning", 1, "Continue did not go on", spec, polls)) return false;
        if (!try waitLogN(log_path, "page t1: url \"http://phish.moss.test:8080/\"", 1, "the page past the warning did not load", spec, polls)) return false;
    }
    sleepMs(400);
    // Quit through the window's close dot, then log out.
    const c = parseDot(readLog(log_path), "close=") orelse return sfail(spec, log_path, "could not find the close dot");
    if (!clickScanout(&q, c[0], c[1])) return sfail(spec, log_path, "click close");
    if (!try waitLogN(log_path, "browser: closed tabs=1", 1, "the browser never closed", spec, polls)) return false;
    sleepMs(300);
    return try desktopLogout(spec, log_path, polls, &q);
}

/// The SHA-256, as hex, of `copies` copies of the fixture at `path`
/// (what a fixture server sends with `repeat`); null if unreadable.
fn fixtureDigest(path: []const u8, copies: usize) ?[64]u8 {
    const one = cwd.readFileAlloc(io, path, gpa, .limited(1 << 20)) catch return null;
    defer gpa.free(one);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (0..copies) |_| h.update(one);
    var sum: [32]u8 = undefined;
    h.final(&sum);
    return std.fmt.bytesToHex(sum, .lower);
}

/// The 64 hex digits after `needle` in the log are `want`.
fn logDigestIs(spec: Spec, log_path: []const u8, needle: []const u8, want: *const [64]u8) !bool {
    const log = readLog(log_path);
    const at = std.mem.indexOf(u8, log, needle) orelse return sfail(spec, log_path, "find a download's digest");
    if (at + needle.len + 64 > log.len) return sfail(spec, log_path, "read a download's digest");
    const got = log[at + needle.len ..][0..64];
    if (!std.mem.eql(u8, got, want)) {
        var b: [240]u8 = undefined;
        reportFailure(spec.name, std.fmt.bufPrint(&b, "{s}{s}, the fixture's {s}", .{ needle, got, want }) catch "the digests differ", log_path);
        return false;
    }
    return true;
}

/// The browser's controls are in its title row: the runtime says where
/// its header went, the address field's centre is on the dots' line
/// when it says the title row (below it when it says the row under),
/// and at 1.0x (a `+1x` row) it must say the title row. Then the
/// window is dragged by the stretch the header leaves it (`grab=`),
/// 60 px down and back: a title row full of controls still moves it.
fn browserTitleRow(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    if (!try waitLogN(log_path, "gui: header row toolbar ", 1, "the browser did not say where its header went", spec, polls)) return false;
    const content = readLog(log_path);
    const at = std.mem.lastIndexOf(u8, content, "gui: header row toolbar ").?;
    const in_row = std.mem.startsWith(u8, content[at + "gui: header row toolbar ".len ..], "in the title row");
    if (onex and !in_row) return sfail(spec, log_path, "at 1.0x the browser's controls are not in its title row");
    const dots = unitDots(content, "browser") orelse return sfail(spec, log_path, "parse the browser's dots");
    const field = widgetCenter(content, "url-t1") orelse return sfail(spec, log_path, "find the address field");
    const dy: u32 = if (field[1] > dots[1]) field[1] - dots[1] else dots[1] - field[1];
    if (in_row and dy > 4) return sfail(spec, log_path, "the address field is not on the title row's line");
    if (!in_row and field[1] <= dots[1] + 8) return sfail(spec, log_path, "the address field is not under the title row");
    // Back, Forward and Reload are disabled on a blank tab (not focusable,
    // so not logged); the two actions at the right edge are.
    for ([_][]const u8{ "findbar", "newtab" }) |id| {
        const w = widgetCenter(content, id) orelse {
            var b: [64]u8 = undefined;
            return sfail(spec, log_path, std.fmt.bufPrint(&b, "the title row has no {s}", .{id}) catch "a control is missing");
        };
        if (w[1] != field[1]) return sfail(spec, log_path, "a title row control is not on the address field's line");
    }
    // Drag by the grab and back (as the explorer drill drags Files).
    const grab = grabAfter(log_path, "[browser] gui: dots ") orelse return sfail(spec, log_path, "the browser's dots line has no grab=");
    const moves = countOccurrences(content, "gui: Web moved to ");
    if (!dragScanout(q, grab[0], grab[1], grab[0], grab[1] + 60)) return sfail(spec, log_path, "drag the browser by its title row");
    if (!try waitLogN(log_path, "gui: Web moved to ", moves + 1, "dragging the browser by its title row's grab did not move it", spec, polls)) return false;
    sleepMs(300);
    if (!dragScanout(q, grab[0], grab[1] + 60, grab[0], grab[1])) return false;
    if (!try waitLogN(log_path, "gui: Web moved to ", moves + 2, "dragging the browser back did not move it", spec, polls)) return false;
    {
        const log = readLog(log_path);
        const first = std.mem.lastIndexOf(u8, log[0..std.mem.lastIndexOf(u8, log, "gui: Web moved to ").?], "gui: Web moved to ") orelse return false;
        const down = parseAfter(log[first..], ",") orelse return false;
        const back = parseAfter(log[std.mem.lastIndexOf(u8, log, "gui: Web moved to ").?..], ",") orelse return false;
        if (down != back + 60) return sfail(spec, log_path, "the title-row drag did not follow the pointer");
    }
    // Where it was: the widgets are announced again at their old places.
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/browser-titlerow.ppm");
    return true;
}

/// Type `url` into the browser's address field (`field`) and go; the
/// page declines it and the window offers it: the offer's Save button
/// is laid out anew (the drill clicks where it was last logged).
fn browserOffer(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, field: [2]u32, url: []const u8) !bool {
    return browserOfferIn(spec, log_path, polls, q, field, url, "t2");
}

/// Type `url` into the second tab's address field and press Enter.
fn browserType(spec: Spec, log_path: []const u8, q: *Qmp, field: [2]u32, url: []const u8) bool {
    if (!clickScanout(q, field[0], field[1])) return sfail(spec, log_path, "click the address field");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    if (!q.typeText(url) or !q.sendKey("ret")) return sfail(spec, log_path, "type an address and Enter");
    return true;
}

/// HTTPS first (2026-12-15), in the second tab. The drill's fixtures
/// serve the same pages on the default ports too (webfix-std on 80,
/// webfix-tls-std on 443 as www.moss.test), and plain.moss.test is
/// the same address with no certificate of its own. (b) A site whose
/// https fails TLS is loaded over http, with the log line that says
/// why and the window's words, and (c) a second visit pays no second
/// try; (a) an address typed without a scheme, and an http redirect,
/// end on https where the site has it; (d) an `http://` the user writes
/// out is loaded as written. The order is the fixtures': each answers
/// its requests here and ends (443's two, 80's three), so the memory
/// is init's again before the slow downloads, and plain's try must
/// meet 443 still listening. Every earlier step of the drill uses an
/// explicit port, which HTTPS first exempts — they load as they did.
fn browserHttpsFirst(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, field: [2]u32) !bool {
    if (!try waitLogN(log_path, "webfix: serving https on 443", 1, "the HTTPS-first TLS fixture never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "webfix: serving http on 80", 1, "the HTTPS-first plain fixture never came up", spec, polls)) return false;
    // (b) No working https: the try fails TLS (www's certificate), and
    // the http page loads, said in the log and by the window.
    if (!browserType(spec, log_path, q, field, "plain.moss.test/about.html")) return false;
    if (!try waitLogN(log_path, ": http://plain.moss.test/about.html: trying https://plain.moss.test/about.html first", 1, "a schemeless address was not tried over https first", spec, polls)) return false;
    if (!try waitLogN(log_path, "https://plain.moss.test/about.html failed (", 1, "the failed https try was not logged with its reason", spec, polls)) return false;
    if (!try waitLogN(log_path, "loading http://plain.moss.test/about.html without HTTPS", 1, "the fallback did not name the http URL", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: url \"http://plain.moss.test/about.html\"", 1, "the fallback did not load the http page", spec, polls)) return false;
    if (!try waitLogN(log_path, "browser: plain.moss.test has no working HTTPS; loaded without it", 1, "the window did not say the page was loaded without HTTPS", spec, polls)) return false;
    // (c) The host is remembered: the next visit goes to http at once.
    const tries = countOccurrences(readLog(log_path), "trying https://plain.moss.test/");
    if (!browserType(spec, log_path, q, field, "plain.moss.test/index.html")) return false;
    if (!try waitLogN(log_path, "page t2: url \"http://plain.moss.test/index.html\"", 1, "the remembered host's page did not load", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "trying https://plain.moss.test/") != tries) return sfail(spec, log_path, "a host that fell back was tried over https again");
    // (a) Schemeless where the site has https: it ends there.
    if (!browserType(spec, log_path, q, field, "www.moss.test/about.html")) return false;
    if (!try waitLogN(log_path, ": http://www.moss.test/about.html: trying https://www.moss.test/about.html first", 1, "a schemeless address was not tried over https first", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: url \"https://www.moss.test/about.html\"", 1, "a schemeless address did not end on https", spec, polls)) return false;
    // An http redirect of a navigation (the fixture on 8080, exempt by
    // its port, sends it to the default port): tried as https.
    if (!browserType(spec, log_path, q, field, "http://www.moss.test:8080/up")) return false;
    if (!try waitLogN(log_path, ": http://www.moss.test/index.html: trying https://www.moss.test/index.html first", 1, "an http redirect was not tried over https first", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t2: url \"https://www.moss.test/index.html\"", 1, "an http redirect did not end on https", spec, polls)) return false;
    // (d) The user's own http:// is loaded as written.
    const www_tries = countOccurrences(readLog(log_path), "trying https://www.moss.test/about.html first");
    if (!browserType(spec, log_path, q, field, "http://www.moss.test/about.html")) return false;
    if (!try waitLogN(log_path, "page t2: url \"http://www.moss.test/about.html\"", 1, "an explicit http:// did not load as written", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "trying https://www.moss.test/about.html first") != www_tries) return sfail(spec, log_path, "an explicit http:// was upgraded");
    // The fixtures have answered all they were asked, and are gone.
    if (!try waitLogN(log_path, "webfix: port 443 done after 2 requests", 1, "the 443 fixture answered other than the drill's two requests", spec, polls)) return false;
    if (!try waitLogN(log_path, "webfix: port 80 done after 3 requests", 1, "the port-80 fixture answered other than the drill's three requests", spec, polls)) return false;
    return true;
}

/// `browserOffer` in the tab `tab` (the one showing).
fn browserOfferIn(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, field: [2]u32, url: []const u8, tab: []const u8) !bool {
    var nb: [160]u8 = undefined;
    const offered = std.fmt.bufPrint(&nb, "browser: download offered: {s}", .{url}) catch return false;
    const n_offered = countOccurrences(readLog(log_path), offered);
    var sb: [48]u8 = undefined;
    const save_at = std.fmt.bufPrint(&sb, "gui: widget save-o{s} at", .{tab}) catch return false;
    const n_save = countOccurrences(readLog(log_path), save_at);
    if (!clickScanout(q, field[0], field[1])) return sfail(spec, log_path, "click the address field for a download");
    sleepMs(200);
    if (!q.chord("meta_l", "a")) return false;
    if (!q.typeText(url) or !q.sendKey("ret")) return sfail(spec, log_path, "type a download's address and Enter");
    if (!try waitLogN(log_path, offered, n_offered + 1, "the window did not offer the download", spec, polls)) return false;
    if (!try waitLogN(log_path, save_at, n_save + 1, "the offer's Save button was not laid out", spec, polls)) return false;
    return true;
}

/// Press Save… on the second tab's offer and name the file in the
/// Save dialog (the `n_dialog`th of the boot).
/// The page's rect for tab `id` once it differs from `was` (or exists,
/// with `was` null): the window lays its leaves out again on a render.
fn browserNewPageRect(log_path: []const u8, id: []const u8, was: ?[4]u32) ?[4]u32 {
    for (0..60) |_| {
        if (pageRect(readLog(log_path), id)) |r| {
            if (was == null or !std.mem.eql(u32, &r, &was.?)) return r;
        }
        sleepMs(250);
    }
    return null;
}

/// How many of a screendump's pixels inside a rect are one of busy.html's
/// band colours: the page's own pixels, not a ground or a black leaf.
fn countBands(img: Ppm, rect: [4]u32) usize {
    const bands = [_][3]u8{ .{ 0x1f, 0x77, 0xb4 }, .{ 0xff, 0x7f, 0x0e }, .{ 0x2c, 0xa0, 0x2c }, .{ 0xd6, 0x27, 0x28 }, .{ 0x94, 0x67, 0xbd }, .{ 0x8c, 0x56, 0x4b }, .{ 0xe3, 0x77, 0xc2 }, .{ 0x7f, 0x7f, 0x7f }, .{ 0xbc, 0xbd, 0x22 }, .{ 0x17, 0xbe, 0xcf } };
    var n: usize = 0;
    var y: usize = rect[1];
    while (y < rect[1] + rect[3] and y < img.h) : (y += 1) {
        var x: usize = rect[0];
        while (x < rect[0] + rect[2] and x < img.w) : (x += 1) {
            const px = pixelAt(img, x, y);
            for (bands) |b| if (std.mem.eql(u8, &px, &b)) {
                n += 1;
                break;
            };
        }
    }
    return n;
}

/// A maximized window's page, reached the way the board's black page was
/// (2026-12-18): the address typed with the suggestions list open (it
/// takes room from the page, so the leaf is resized as the load starts),
/// Enter, a dark interstitial that navigates by a form at once
/// (boot/web/hop.html) to a page that then stays busy for 3 s
/// (busy.html). Its pixels must be on the screen before, during and
/// after the busy stretch. At the +1x row's 1920-wide scanout the
/// maximized leaf's buffer with a tile of 273 rows each way was past the
/// kernel's bound for one shared buffer, refused in silence, and the leaf
/// stayed black.
fn browserMaximizedBusy(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    const field = widgetCenter(readLog(log_path), "url-t1") orelse return sfail(spec, log_path, "find the first address field");
    if (!webbarType(spec, log_path, q, field, "http://www.moss.test:8080/hop.html")) return false;
    sleepMs(300);
    const loops = countOccurrences(readLog(log_path), "page t1: title \"moss fixture: busy looping\"");
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "page t1: title \"moss fixture: hop\"", 1, "the interstitial never loaded", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t1: title \"moss fixture: busy looping\"", loops + 1, "the interstitial's navigation never reached the busy page's loop", spec, polls)) return false;
    const r = pageRect(readLog(log_path), "t1") orelse return sfail(spec, log_path, "find the maximized page's rect");
    const area = @as(usize, r[2]) * r[3];
    var shots: [2]usize = .{ 0, 0 };
    for (0..2) |k| {
        if (k == 1 and !try waitLogN(log_path, "page t1: title \"moss fixture: busy done\"", loops + 1, "the busy page's loop never ended", spec, polls)) return false;
        sleepMs(400);
        const path = if (k == 0) check_dir ++ "/browser-maxbusy-0.ppm" else check_dir ++ "/browser-maxbusy-1.ppm";
        _ = q.screendump(path);
        const img = readPpm(path) orelse return sfail(spec, log_path, "read the maximized page's screendump");
        shots[k] = countBands(img, r);
        if (shots[k] * 3 < area) {
            var b: [200]u8 = undefined;
            reportFailure(spec.name, std.fmt.bufPrint(&b, "the maximized page ({d}x{d}) is not on the screen {s} its busy stretch: {d} of {d} px are its colours", .{ r[2], r[3], if (k == 0) "during" else "after", shots[k], area }) catch "the maximized page is not shown", log_path);
            return false;
        }
    }
    std.debug.print("{s}: the maximized page {d}x{d} after a script's navigation: {d} and {d} of {d} px its own during and after its busy stretch\n", .{ spec.name, r[2], r[3], shots[0], shots[1], area });
    if (std.mem.indexOf(u8, readLog(log_path), "the page cannot be shown") != null) return sfail(spec, log_path, "a page had no buffer to be shown in");
    return true;
}

/// Two tabs in a maximized window (2026-12-17, the Pi): the second tab's
/// page was laid out at 1920x472 under the tab strip and the lower half
/// of the window was left black, because the hidden tab's page leaf took
/// half the room. Maximized, the page runs to the window's bottom; with
/// the strip shown it is as tall as before less the strip, for either
/// tab; with the second tab closed it is as before.
fn browserTabsMaximized(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    const before = pageRect(readLog(log_path), "t1") orelse return sfail(spec, log_path, "find the first page's rect");
    const max_dot = parseDot(readLog(log_path), "max=") orelse return sfail(spec, log_path, "find the browser's maximize dot");
    const maxed = countOccurrences(readLog(log_path), "[browser] gui: maximized");
    if (!clickScanout(q, max_dot[0], max_dot[1])) return sfail(spec, log_path, "click the browser's maximize dot");
    if (!try waitLogN(log_path, "[browser] gui: maximized", maxed + 1, "the browser did not maximize", spec, polls)) return false;
    const one = browserNewPageRect(log_path, "t1", before) orelse return sfail(spec, log_path, "the maximized window did not lay its page out again");
    // New Tab where the maximized window logged it, not where the small
    // one had (the widgets are logged a render after the page's leaf).
    for (0..60) |_| {
        const log = readLog(log_path);
        const max_at = std.mem.lastIndexOf(u8, log, "[browser] gui: maximized") orelse 0;
        if (std.mem.lastIndexOf(u8, log, "gui: widget newtab at ")) |w| if (w > max_at) break;
        sleepMs(250);
    }
    sleepMs(300);
    const newtab = widgetCenter(readLog(log_path), "newtab") orelse return sfail(spec, log_path, "find New Tab in the maximized window");
    if (!clickScanout(q, newtab[0], newtab[1])) return sfail(spec, log_path, "click New Tab in the maximized window");
    const two = browserNewPageRect(log_path, "t3", null) orelse return sfail(spec, log_path, "the third tab's page was never laid out");
    var b: [200]u8 = undefined;
    if (two[1] <= one[1] or two[1] + two[3] != one[1] + one[3] or two[2] != one[2]) {
        reportFailure(spec.name, std.fmt.bufPrint(&b, "with two tabs the page is {d}x{d} at y={d}; alone it was {d}x{d} at y={d}: it should end where that one did", .{ two[2], two[3], two[1], one[2], one[3], one[1] }) catch "two tabs: the page's size", log_path);
        return false;
    }
    // The strip's tabs are logged where the maximized window put them
    // after the new page's leaf: a tab line from before is the small
    // window's (once, under load, the click went there).
    for (0..60) |_| {
        const log = readLog(log_path);
        const page_at = std.mem.lastIndexOf(u8, log, "gui: page t3 at ") orelse 0;
        if (std.mem.lastIndexOf(u8, log, "gui: tab tabs 1 at ")) |tab_at| if (tab_at > page_at) break;
        sleepMs(250);
    }
    sleepMs(300);
    const first = tabCenter(readLog(log_path), "tabs", 0) orelse return sfail(spec, log_path, "find the first tab");
    if (!clickScanout(q, first[0], first[1])) return sfail(spec, log_path, "click the first tab");
    const back = browserNewPageRect(log_path, "t1", one) orelse return sfail(spec, log_path, "the first tab's page was not laid out under the strip");
    if (!std.mem.eql(u32, &back, &two)) {
        reportFailure(spec.name, std.fmt.bufPrint(&b, "switched back, the first tab's page is {d}x{d} at y={d}; the second's was {d}x{d} at y={d}", .{ back[2], back[3], back[1], two[2], two[3], two[1] }) catch "switched back: the page's size", log_path);
        return false;
    }
    sleepMs(500);
    const close = tabClose(readLog(log_path), "tabs", 1) orelse return sfail(spec, log_path, "find the third tab's close glyph");
    if (!clickScanout(q, close[0], close[1])) return sfail(spec, log_path, "click the third tab's close glyph");
    if (!try waitLogN(log_path, "page t3: reaped", 1, "closing the third tab did not reap its page", spec, polls)) return false;
    const alone = browserNewPageRect(log_path, "t1", back) orelse return sfail(spec, log_path, "the page was not laid out again with one tab");
    if (!std.mem.eql(u32, &alone, &one)) {
        reportFailure(spec.name, std.fmt.bufPrint(&b, "one tab again, the page is {d}x{d} at y={d}; it was {d}x{d} at y={d}", .{ alone[2], alone[3], alone[1], one[2], one[3], one[1] }) catch "one tab again: the page's size", log_path);
        return false;
    }
    std.debug.print("[note] {s}: maximized, one tab {d}x{d}, two tabs {d}x{d} for either\n", .{ spec.name, one[2], one[3], two[2], two[3] });
    sleepMs(300);
    return true;
}

/// Pages charged by what they commit (DESIGN, "Committed memory"): five
/// more tabs beside the first, all live at once where the Web app's
/// account once held two, then closed, each page reaped. Three load a
/// small page and two stay blank (each a page domain all the same): the
/// system has sixteen sockets (`net/tcp.zig`), and beside the drill's
/// downloads and the pages' kept connections a fourth page's fetch was
/// refused `no_space`, whatever the wait. Then the first tab opens a
/// page whose script asks for memory until it is refused: the script's
/// task ends in an out of memory and the page goes on (its later task
/// retitles it), its tab not killed. (In the first tab, which the
/// window's close reaps: a tab whose title changed under the strip
/// took the close glyph's click as a choice of tab.)
fn browserManyTabs(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    const urls = [_][]const u8{
        "http://www.moss.test:8080/about.html",
        "http://www.moss.test:8080/scroll.html",
        "http://www.moss.test:8080/form.html",
        "",
        "",
    };
    var ids: [urls.len][8]u8 = undefined;
    var id_len: [urls.len]usize = undefined;
    for (urls, 0..) |u, i| {
        const id = std.fmt.bufPrint(&ids[i], "t{d}", .{i + 4}) catch unreachable;
        id_len[i] = id.len;
        var nb: [64]u8 = undefined;
        const newtab = widgetCenter(readLog(log_path), "newtab") orelse return sfail(spec, log_path, "find New Tab for the many tabs");
        if (!clickScanout(q, newtab[0], newtab[1])) return sfail(spec, log_path, "click New Tab for the many tabs");
        if (!try waitLogN(log_path, std.fmt.bufPrint(&nb, "gui: widget url-{s} at", .{id}) catch unreachable, 1, "a new tab's address field never appeared", spec, polls)) return false;
        sleepMs(300);
        if (u.len == 0) {
            // A blank tab: a page domain with no document, answering.
            if (!try waitLogN(log_path, std.fmt.bufPrint(&nb, "page {s}: found 0", .{id}) catch unreachable, 1, "a blank tab's page never answered", spec, polls)) return false;
            continue;
        }
        if (!q.typeText(u) or !q.sendKey("ret")) return sfail(spec, log_path, "type a URL into a new tab");
        if (!try waitLogN(log_path, std.fmt.bufPrint(&nb, "page {s}: load done", .{id}) catch unreachable, 1, "a small page in one of the five tabs did not load", spec, polls)) return false;
        sleepMs(500);
    }
    {
        // All five live beside the first: none died.
        const log = readLog(log_path);
        var nb: [64]u8 = undefined;
        for (&ids, id_len) |*pid, n| {
            if (std.mem.indexOf(u8, log, std.fmt.bufPrint(&nb, "page {s}: crashed", .{pid[0..n]}) catch unreachable) != null) return sfail(spec, log_path, "a page of the five tabs died");
        }
    }
    std.debug.print("[note] {s}: six tabs live at once (the first and five more)\n", .{spec.name});
    if (!try browserCloseTabs(spec, log_path, polls, q, &ids, &id_len)) return false;
    // The hungry page, in the first tab.
    const ooms = countOccurrences(readLog(log_path), "script: out of memory in ");
    const field = widgetCenter(readLog(log_path), "url-t1") orelse return sfail(spec, log_path, "find the first tab's address field");
    if (!clickScanout(q, field[0], field[1])) return sfail(spec, log_path, "click the first tab's address field");
    sleepMs(300);
    if (!q.chord("meta_l", "a") or !q.typeText("http://www.moss.test:8080/hungry.html") or !q.sendKey("ret")) return sfail(spec, log_path, "type the hungry page's URL");
    if (!try waitLogN(log_path, "script: out of memory in ", ooms + 1, "the hungry page's script was never refused memory", spec, polls)) return false;
    if (!try waitLogN(log_path, "page t1: title \"moss fixture: hungry alive after\"", 1, "the hungry page did not go on after its script was refused memory", spec, polls)) return false;
    {
        const log = readLog(log_path);
        const hungry_at = std.mem.indexOf(u8, log, "moss fixture: hungry").?;
        if (std.mem.indexOfPos(u8, log, hungry_at, "page t1: crashed") != null) return sfail(spec, log_path, "the hungry page was killed for asking for memory");
        const at = std.mem.lastIndexOf(u8, log, "script: out of memory in ").?;
        const end = std.mem.indexOfScalarPos(u8, log, at, '\n') orelse log.len;
        std.debug.print("[note] {s}: the hungry page: {s}\n", .{ spec.name, log[at..end] });
    }
    sleepMs(300);
    return true;
}

/// Close the tabs after the first, `ids` in the strip's order, from the
/// last: each page reaped. From the last, because the strip is not
/// logged again after a close, and a tab's place moves when one before
/// it goes (a close glyph read before was then a click on a tab).
fn browserCloseTabs(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, ids: []const [8]u8, id_len: []const usize) !bool {
    var k = ids.len;
    while (k > 0) {
        k -= 1;
        const id = &ids[k];
        const n = id_len[k];
        sleepMs(300);
        var nb: [64]u8 = undefined;
        const reaped = std.fmt.bufPrint(&nb, "page {s}: reaped", .{id[0..n]}) catch unreachable;
        // A strip laid out again between the read and the click (a new
        // tab's title arriving) takes the click as a choice of tab: the
        // glyph is read and clicked again until the page is reaped.
        var tries: usize = 0;
        while (tries < 6 and countOccurrences(readLog(log_path), reaped) == 0) : (tries += 1) {
            const close = tabClose(readLog(log_path), "tabs", k + 1) orelse return sfail(spec, log_path, "find a many-tab close glyph");
            if (!clickScanout(q, close[0], close[1])) return sfail(spec, log_path, "click a many-tab close glyph");
            for (0..16) |_| {
                if (countOccurrences(readLog(log_path), reaped) != 0) break;
                sleepMs(250);
            }
        }
        if (!try waitLogN(log_path, reaped, 1, "closing one of the many tabs did not reap its page", spec, polls)) return false;
    }
    sleepMs(300);
    return true;
}

fn browserSaveOffer(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, name: []const u8, n_dialog: usize) !bool {
    const save = widgetCenter(readLog(log_path), "save-ot2") orelse return sfail(spec, log_path, "find the offer's Save button");
    if (!clickScanout(q, save[0], save[1])) return sfail(spec, log_path, "click Save on the offer");
    if (!try waitLogN(log_path, "chooser: save dialog", n_dialog, "the Save dialog did not open for the download", spec, polls)) return false;
    sleepMs(300); // the dialog takes the keyboard as it opens
    if (!q.chord("meta_l", "a") or !q.typeText(name) or !q.sendKey("ret")) return false;
    return true;
}

fn explorerDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "gui: ready", 1, "the explorer never came up", spec, polls)) return false;
    // The right pane (id "files") lists the current directory.
    const g = waitListGeom(spec, log_path, polls, "files") orelse {
        reportFailure(spec.name, "could not parse the file list's geometry", log_path);
        return false;
    };
    const cx = g[0];
    const rows_top = g[1];
    const row_h = g[2];
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    _ = q.screendump(check_dir ++ "/explorer-polish.ppm");
    // The toolbar is the title row (the window's header): what the
    // frame keeps of it still moves the window. Dragged by the spot the
    // runtime says no widget takes, down and back to where it was.
    {
        if (countOccurrences(readLog(log_path), "gui: header row toolbar in the title row") == 0) return sfail(spec, log_path, "Files' toolbar is not in the title row");
        const grab = grabAfter(log_path, "gui: dots ") orelse return sfail(spec, log_path, "Files' dots line has no grab=");
        if (!dragScanout(&q, grab[0], grab[1], grab[0], grab[1] + 60)) return sfail(spec, log_path, "drag Files by its title row");
        if (!try waitLogN(log_path, "gui: Files moved to", 1, "a drag at the title row's grab did not move Files", spec, polls)) return false;
        sleepMs(300);
        if (!dragScanout(&q, grab[0], grab[1] + 60, grab[0], grab[1])) return false;
        if (!try waitLogN(log_path, "gui: Files moved to", 2, "Files did not move back", spec, polls)) return false;
        const log = readLog(log_path);
        const first = std.mem.indexOf(u8, log, "gui: Files moved to ") orelse return false;
        const down = parseAfter(log[first..], ",") orelse return false;
        const back = parseAfter(log[std.mem.lastIndexOf(u8, log, "gui: Files moved to ").?..], ",") orelse return false;
        if (down != back + 60) return sfail(spec, log_path, "the title-row drag did not follow the pointer");
        sleepMs(300);
    }
    if (!try filesBasicsDrive(spec, log_path, polls, &q)) return false;
    // Click the first row (a directory), then Enter to open it.
    if (!clickScanout(&q, cx, rows_top + row_h / 2)) {
        reportFailure(spec.name, "QMP could not click a folder", log_path);
        return false;
    }
    sleepMs(300);
    if (!q.sendKey("ret")) {
        reportFailure(spec.name, "QMP could not send Enter", log_path);
        return false;
    }
    sleepMs(400);
    // Now mint a read-only sub-view of this folder ("Open read-only"): the
    // explorer derives a narrower, read-only capability and browses inside
    // it — the standout filesystem feature.
    if (!q.chord2("shift", "meta_l", "l")) return sfail(spec, log_path, "open read-only view");
    sleepMs(400);
    // Close through the shared window frame.
    const c = parseDot(readLog(log_path), "close=") orelse {
        reportFailure(spec.name, "could not find the close dot", log_path);
        return false;
    };
    if (!clickScanout(&q, c[0], c[1])) {
        reportFailure(spec.name, "QMP could not click close", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "explorer: closed at /", 1, "the explorer never closed", spec, polls)) return false;
    // depth=1 proves the read-only sub-view was minted and is active (the
    // app increments depth only when fs-derive succeeds).
    const depth = parseAfter(readLog(log_path), "depth=") orelse {
        reportFailure(spec.name, "could not parse the explorer's view depth", log_path);
        return false;
    };
    if (depth != 1) {
        var b: [96]u8 = undefined;
        reportFailure(spec.name, std.fmt.bufPrint(&b, "expected to be in a derived read-only view (depth 1), got depth {d}", .{depth}) catch "wrong depth", log_path);
        return false;
    }
    // The derived view must be genuinely read-only, though the base disk
    // view is read-write — proving the capability was narrowed, not faked.
    if (std.mem.indexOf(u8, readLog(log_path), "depth=1 ro=yes") == null) {
        reportFailure(spec.name, "the derived sub-view was not read-only", log_path);
        return false;
    }
    return true;
}

/// Files' basics, at the top of a writable view: New Folder by its
/// button and by Shift Cmd N, a name refused (one already there, one
/// with a /, and one the filesystem will not take, with its own word),
/// the folder listed (the listing is `ls`, so it is on the disk), a
/// rename by F2, a folder made inside it, Backspace back up, and a
/// delete by the Delete key whose sheet counts what goes with it;
/// Escape on a second delete keeps the folder.
fn filesBasicsDrive(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    const Sheet = struct {
        fn wait(sp: Spec, lp: []const u8, pl: *u64, before: usize, what: []const u8) !bool {
            if (!try waitLogN(lp, "gui: widget yes at", before + 1, what, sp, pl)) return false;
            sleepMs(300);
            return true;
        }
        fn sheets(lp: []const u8) usize {
            return countOccurrences(readLog(lp), "gui: widget yes at");
        }
        fn name(sp: Spec, lp: []const u8, pl: *u64, qq: *Qmp, text: []const u8, says: []const u8, n: usize) !bool {
            if (!qq.chord("meta_l", "a") or !qq.typeText(text) or !qq.sendKey("ret")) return sfail(sp, lp, "type a name into a Files sheet");
            return waitLogN(lp, says, n, "a Files sheet did not answer a name as it should", sp, pl);
        }
    };
    // The top of the disk takes no new entries (the filesystem says
    // `denied`, and Files says so): the work is done in `data`, the
    // fourth folder (assets, boot, conf, data, ...: `boot` is the
    // archive's overlay).
    {
        const g0 = parseListGeom(readLog(log_path), "files") orelse return sfail(spec, log_path, "the file list was logged short");
        if (!clickScanout(q, g0[0], g0[1] + 3 * g0[2] + g0[2] / 2)) return sfail(spec, log_path, "click data");
        sleepMs(300);
        if (!q.sendKey("ret")) return false;
        if (!try waitLogN(log_path, "gui: breadcrumb location index=0", 1, "Enter did not open data", spec, polls)) return false;
        sleepMs(400);
    }
    const rows_before = listCount(readLog(log_path), "files");
    // The button.
    var before = Sheet.sheets(log_path);
    const new_btn = widgetCenter(readLog(log_path), "new") orelse return sfail(spec, log_path, "no New Folder button was logged");
    if (!clickScanout(q, new_btn[0], new_btn[1])) return sfail(spec, log_path, "click New Folder");
    if (!try Sheet.wait(spec, log_path, polls, before, "New Folder did not open its sheet")) return false;
    _ = q.screendump(check_dir ++ "/files-new.ppm");
    if (!try Sheet.name(spec, log_path, polls, q, "Projects", "files: made folder data/Projects", 1)) return false;
    if (!try waitLogN(log_path, "gui: list files ", 1, "Files did not list its folder", spec, polls)) return false;
    sleepMs(400);
    if (listCount(readLog(log_path), "files") != rows_before + 1) return sfail(spec, log_path, "the new folder was not listed");
    // The key, and names refused: the sheet stays and says why.
    before = Sheet.sheets(log_path);
    if (!q.chord2("shift", "meta_l", "n")) return sfail(spec, log_path, "press Shift Cmd N");
    if (!try Sheet.wait(spec, log_path, polls, before, "Shift Cmd N did not open New Folder")) return false;
    if (!try Sheet.name(spec, log_path, polls, q, "Projects", "files: name refused: There is already a folder called \u{201c}Projects\u{201d} here.", 1)) return false;
    if (!try Sheet.name(spec, log_path, polls, q, "a/b", "files: name refused: A name cannot hold a /.", 1)) return false;
    if (!try Sheet.name(spec, log_path, polls, q, "a-name-far-too-long-for-the-filesystem-to-take-1234567890", "(bad_path)", 1)) return false;
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/files-refused.ppm");
    if (!try Sheet.name(spec, log_path, polls, q, "Drafts", "files: made folder data/Drafts", 1)) return false;
    sleepMs(400);
    if (listCount(readLog(log_path), "files") != rows_before + 2) return sfail(spec, log_path, "the second folder was not listed");
    // F2 renames the folder just made (it is selected).
    before = Sheet.sheets(log_path);
    if (!q.sendKey("f2")) return sfail(spec, log_path, "press F2");
    if (!try Sheet.wait(spec, log_path, polls, before, "F2 did not open Rename")) return false;
    if (!q.chord("meta_l", "a") or !q.typeText("Notes")) return sfail(spec, log_path, "type a new name");
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/files-rename.ppm");
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "files: renamed data/Drafts to Notes", 1, "F2 did not rename the folder", spec, polls)) return false;
    sleepMs(400);
    // Into Notes (the first row: capitals sort first), a folder made
    // there, and Backspace back up.
    const g = parseListGeom(readLog(log_path), "files") orelse return sfail(spec, log_path, "the file list was logged short");
    if (!clickScanout(q, g[0], g[1] + g[2] / 2)) return sfail(spec, log_path, "click Notes");
    sleepMs(300);
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "gui: breadcrumb location index=1", 1, "Enter did not open Notes", spec, polls)) return false;
    before = Sheet.sheets(log_path);
    if (!q.chord2("shift", "meta_l", "n")) return false;
    if (!try Sheet.wait(spec, log_path, polls, before, "New Folder did not open inside Notes")) return false;
    if (!try Sheet.name(spec, log_path, polls, q, "inner", "files: made folder data/Notes/inner", 1)) return false;
    sleepMs(300);
    const ups = countOccurrences(readLog(log_path), "gui: action up");
    if (!q.sendKey("backspace")) return false;
    if (!try waitLogN(log_path, "gui: action up", ups + 1, "Backspace did not go up", spec, polls)) return false;
    sleepMs(400);
    // Delete: the sheet names the folder and counts what goes with it.
    if (!clickScanout(q, g[0], g[1] + g[2] / 2)) return sfail(spec, log_path, "select Notes");
    sleepMs(300);
    before = Sheet.sheets(log_path);
    if (!q.sendKey("delete")) return false;
    if (!try Sheet.wait(spec, log_path, polls, before, "Delete did not ask first")) return false;
    if (!try waitLogN(log_path, "files: asked to delete Notes: 1 folders, 0 files in it", 1, "the delete sheet did not count the folder's contents", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/files-delete.ppm");
    const yes = widgetCenter(readLog(log_path), "yes") orelse return false;
    if (!clickScanout(q, yes[0], yes[1])) return sfail(spec, log_path, "click Delete on the sheet");
    if (!try waitLogN(log_path, "files: deleted data/Notes with 1 items in it", 1, "the folder was not deleted", spec, polls)) return false;
    sleepMs(400);
    if (listCount(readLog(log_path), "files") != rows_before + 1) return sfail(spec, log_path, "the deleted folder was still listed");
    // A second delete, put away with Escape: nothing goes.
    if (!clickScanout(q, g[0], g[1] + g[2] / 2)) return false;
    sleepMs(300);
    before = Sheet.sheets(log_path);
    if (!q.sendKey("delete")) return false;
    if (!try Sheet.wait(spec, log_path, polls, before, "Delete did not ask first the second time")) return false;
    const nos = countOccurrences(readLog(log_path), "gui: action no");
    if (!q.sendKey("esc")) return false;
    if (!try waitLogN(log_path, "gui: action no", nos + 1, "Escape did not put the delete sheet away", spec, polls)) return false;
    sleepMs(400);
    if (countOccurrences(readLog(log_path), "files: deleted data/Projects") != 0) return sfail(spec, log_path, "Escape deleted the folder");
    return true;
}

/// The Console drill: the log viewer comes up with the boot log, is
/// filtered to one source (typed, then Filter), paused, a row selected,
/// and closed with Cmd-W; the app's own notes carry each step.
/// The Software Update drill: the window says what is running; the
/// server's address is typed and saved; Check is offered drill-5;
/// Install fetches it, the service checks and writes it; the window
/// says it is installed, and is closed without restarting.
fn softupdateDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "gui: ready", 1, "Software Update never came up", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(800);
    // With no server set, Check says so and nothing is fetched.
    const check = widgetCenter(readLog(log_path), "check") orelse return sfail(spec, log_path, "no Check button was logged");
    if (!clickScanout(&q, check[0], check[1])) return sfail(spec, log_path, "click Check");
    if (!try waitLogN(log_path, "softupdate: not checked: No update server is set", 1, "a check with no server did not say so", spec, polls)) return false;
    const field = widgetCenter(readLog(log_path), "server-0") orelse return sfail(spec, log_path, "no server field was logged");
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the server field");
    sleepMs(200);
    if (!q.typeText("http://10.0.2.100:9002") or !q.sendKey("ret")) return sfail(spec, log_path, "type the server");
    if (!try waitLogN(log_path, "softupdate: server saved", 1, "the server was not saved", spec, polls)) return false;
    sleepMs(300);
    if (!clickScanout(&q, check[0], check[1])) return sfail(spec, log_path, "click Check again");
    if (!try waitLogN(log_path, "softupdate: offered drill-5", 1, "the server's update was not offered", spec, polls)) return false;
    sleepMs(600);
    _ = q.screendump(check_dir ++ "/updgui-offer.ppm");
    const install = widgetCenter(readLog(log_path), "install") orelse return sfail(spec, log_path, "no Install button was logged");
    if (!clickScanout(&q, install[0], install[1])) return sfail(spec, log_path, "click Install");
    if (!try waitLogN(log_path, "softupdate: installed drill-5", 1, "the update was not installed", spec, polls)) return false;
    sleepMs(600);
    _ = q.screendump(check_dir ++ "/updgui-installed.ppm");
    // Made as large as the screen, the window keeps its buttons and
    // the server at its bottom and gives the room to what it says: it
    // had left them in a band at the top, with nothing below (the
    // user's photograph of it on the Pi).
    const max_dot = parseDot(readLog(log_path), "max=") orelse return sfail(spec, log_path, "find the maximize dot");
    const save_before = widgetCenter(readLog(log_path), "save") orelse return sfail(spec, log_path, "find Save");
    if (!clickScanout(&q, max_dot[0], max_dot[1])) return sfail(spec, log_path, "click the maximize dot");
    if (!try waitLogN(log_path, "gui: maximized", 1, "the window did not maximize", spec, polls)) return false;
    sleepMs(800);
    _ = q.screendump(check_dir ++ "/updgui-max.ppm");
    const save_after = widgetCenter(readLog(log_path), "save") orelse return sfail(spec, log_path, "find Save in the larger window");
    if (save_after[1] < 800 or save_after[1] <= save_before[1] + 100) return sfail(spec, log_path, "the larger window left its controls where the smaller one had them");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Software Update");
    return try waitLogN(log_path, "softupdate: closed", 1, "Software Update did not close", spec, polls);
}

/// The Help drill: the window opens on a guide, its page loaded from
/// this program and not a network (there is none in the profile); a
/// row of the list shows another page; a phrase is searched for and the
/// list is the pages that say it; a page of the result is opened.
fn helpDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "gui: ready", 1, "Help never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "webpage: loading http://docs.moss.internal/getting-started", 1, "the first page was never asked for", spec, polls)) return false;
    if (!try waitLogN(log_path, "webpage: loaded in", 1, "the first page never loaded", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(1200);
    _ = q.screendump(check_dir ++ "/help.ppm");
    // The guides: the first row is another page than the one shown.
    const g = waitListGeom(spec, log_path, polls, "guides") orelse return sfail(spec, log_path, "the guides' geometry was not logged");
    if (listCount(readLog(log_path), "guides") < 20) return sfail(spec, log_path, "the list shows too few guides");
    if (listCount(readLog(log_path), "commands") < 150) return sfail(spec, log_path, "the list shows too few commands");
    if (!clickScanout(&q, g[0], g[1] + g[2] / 2)) return sfail(spec, log_path, "click the first guide");
    if (!try waitLogN(log_path, "webpage: loaded in", 2, "the page chosen from the list never loaded", spec, polls)) return false;
    // Search: the pages that say a phrase few pages say.
    const field = widgetCenter(readLog(log_path), "find-0") orelse return sfail(spec, log_path, "no search field was logged");
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the search field");
    sleepMs(200);
    if (!q.typeText("from-bits") or !q.sendKey("ret")) return sfail(spec, log_path, "type the search");
    const found = waitListGeom(spec, log_path, polls, "found") orelse return sfail(spec, log_path, "the search's list was not logged");
    const n = listCount(readLog(log_path), "found");
    if (n == 0 or n > 12) return sfail(spec, log_path, "the search did not narrow the pages");
    if (!clickScanout(&q, found[0], found[1] + found[2] / 2)) return sfail(spec, log_path, "open a found page");
    if (!try waitLogN(log_path, "webpage: loaded in", 3, "the found page never loaded", spec, polls)) return false;
    sleepMs(800);
    _ = q.screendump(check_dir ++ "/help-found.ppm");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Help");
    return try waitLogN(log_path, "help: closed", 1, "Help did not close", spec, polls);
}

fn consoleDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "gui: ready", 1, "Console never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "console: up total=", 1, "the log was never read", spec, polls)) return false;
    const total = parseAfter(readLog(log_path), "console: up total=") orelse 0;
    if (total < 20) return sfail(spec, log_path, "the boot log read back too few lines");
    const g = waitListGeom(spec, log_path, polls, "lines") orelse return sfail(spec, log_path, "the table's geometry was not logged");
    if (listCount(readLog(log_path), "lines") < 20) return sfail(spec, log_path, "the table shows too few rows");
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(1200); // a tick: the table follows the newest line
    _ = q.screendump(check_dir ++ "/console.ppm");
    // Filter to the font service's lines: click the field, type, Filter.
    const field = widgetCenter(readLog(log_path), "filter-0") orelse return sfail(spec, log_path, "no filter field was logged");
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the filter field");
    sleepMs(200);
    if (!q.typeText("fontsvc")) return sfail(spec, log_path, "type the filter");
    const apply = widgetCenter(readLog(log_path), "apply") orelse return sfail(spec, log_path, "no Filter button was logged");
    if (!clickScanout(&q, apply[0], apply[1])) return sfail(spec, log_path, "click Filter");
    if (!try waitLogN(log_path, "console: filter 'fontsvc' matched=", 1, "the filter was not applied", spec, polls)) return false;
    const matched = parseAfter(readLog(log_path), "console: filter 'fontsvc' matched=") orelse 0;
    if (matched == 0 or matched >= total) return sfail(spec, log_path, "the filter did not narrow the table");
    sleepMs(600);
    _ = q.screendump(check_dir ++ "/console-filtered.ppm");
    // Pause, select the first row, and read its whole line below.
    const pause = widgetCenter(readLog(log_path), "pause") orelse return sfail(spec, log_path, "no Pause button was logged");
    if (!clickScanout(&q, pause[0], pause[1])) return sfail(spec, log_path, "click Pause");
    if (!try waitLogN(log_path, "console: paused", 1, "the log did not pause", spec, polls)) return false;
    sleepMs(300);
    if (!clickScanout(&q, g[0], g[1] + g[2] / 2)) return sfail(spec, log_path, "select a row");
    sleepMs(600);
    _ = q.screendump(check_dir ++ "/console-paused.ppm");
    // Close: the app is essential, so the boot ends.
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Console");
    return try waitLogN(log_path, "console: closed", 1, "Console did not close", spec, polls);
}

/// The Activity drill: the task manager lists the profile's units with
/// win-alpha and win-beta among them. Quit win-alpha (its graceful close),
/// Force Quit win-beta (confirmed), watch init stop each and the table
/// flip its rows, open the System tab, maximize the window and see the
/// table laid out again; then close Activity (Cmd-W) to end the boot.
fn activityDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "activity: row ", 1, "the table logged no rows", spec, polls)) return false;
    if (!try waitLogN(log_path, "activity: machine cores=", 1, "the machine panel never read sysinfo", spec, polls)) return false;
    const g = waitListGeom(spec, log_path, polls, "procs") orelse {
        reportFailure(spec.name, "could not parse the table's geometry", log_path);
        return false;
    };
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    _ = q.screendump(check_dir ++ "/activity.ppm");
    // Quit: win-alpha is asked to close and closes itself, like Cmd-W.
    const row = activityRow(readLog(log_path), "win-alpha") orelse {
        reportFailure(spec.name, "win-alpha has no row in the table", log_path);
        return false;
    };
    if (!clickScanout(&q, g[0], g[1] + g[2] * row + g[2] / 2)) return sfail(spec, log_path, "click win-alpha's row");
    sleepMs(400);
    const quit = widgetCenter(readLog(log_path), "quit") orelse {
        reportFailure(spec.name, "no Quit button was logged", log_path);
        return false;
    };
    if (!clickScanout(&q, quit[0], quit[1])) return sfail(spec, log_path, "click Quit");
    if (!try waitLogN(log_path, "activity: quit Alpha ok=true", 1, "the quit request was not accepted", spec, polls)) return false;
    if (!try waitLogN(log_path, "win-alpha: closed", 1, "win-alpha did not close itself", spec, polls)) return false;
    if (!try waitLogN(log_path, "activity: win-alpha running=false", 1, "the table never showed win-alpha down", spec, polls)) return false;
    // Force Quit: win-beta is destroyed by init, through the confirm step.
    const row_b = activityRow(readLog(log_path), "win-beta") orelse {
        reportFailure(spec.name, "win-beta has no row in the table", log_path);
        return false;
    };
    if (!clickScanout(&q, g[0], g[1] + g[2] * row_b + g[2] / 2)) return sfail(spec, log_path, "click win-beta's row");
    sleepMs(400);
    const force = widgetCenter(readLog(log_path), "force") orelse {
        reportFailure(spec.name, "no Force Quit button was logged", log_path);
        return false;
    };
    if (!clickScanout(&q, force[0], force[1])) return sfail(spec, log_path, "click Force Quit");
    if (!try waitLogN(log_path, "gui: widget confirm-force at", 1, "the confirm step never appeared", spec, polls)) return false;
    sleepMs(300);
    const confirm = widgetCenter(readLog(log_path), "confirm-force") orelse {
        reportFailure(spec.name, "no confirm button was logged", log_path);
        return false;
    };
    _ = q.screendump(check_dir ++ "/activity-confirm.ppm");
    if (!clickScanout(&q, confirm[0], confirm[1])) return sfail(spec, log_path, "click the confirm button");
    if (!try waitLogN(log_path, "activity: stop win-beta ok=true", 1, "the stop was not accepted", spec, polls)) return false;
    if (!try waitLogN(log_path, "activity: win-beta running=false", 1, "the table never showed win-beta down", spec, polls)) return false;
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/activity-stopped.ppm");
    // The System tab: every domain on the machine (this unit holds the
    // introspect grant the system init honours).
    const tab = tabCenter(readLog(log_path), "tabs", 1) orelse {
        reportFailure(spec.name, "the System tab was not logged", log_path);
        return false;
    };
    if (!clickScanout(&q, tab[0], tab[1])) return sfail(spec, log_path, "click the System tab");
    if (!try waitLogN(log_path, "activity: system domains=", 1, "the System tab never listed the domains", spec, polls)) return false;
    sleepMs(400);
    _ = q.screendump(check_dir ++ "/activity-system.ppm");
    // Maximize: the table grows into the work area instead of scrolling.
    const mx = activityDot(readLog(log_path), "max=") orelse {
        reportFailure(spec.name, "could not find Activity's maximize dot", log_path);
        return false;
    };
    const domain_lists = countOccurrences(readLog(log_path), "gui: list domains ");
    if (!clickScanout(&q, mx[0], mx[1])) return sfail(spec, log_path, "click maximize");
    if (!try waitLogN(log_path, "gui: list domains ", domain_lists + 1, "the maximized table was not laid out again", spec, polls)) return false;
    sleepMs(400);
    _ = q.screendump(check_dir ++ "/activity-max.ppm");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Activity");
    if (!try waitLogN(log_path, "activity: closed", 1, "Activity never closed", spec, polls)) return false;
    return true;
}

/// One of Activity's traffic-light dots. Activity is the one window in
/// the drill taller than 400 px, and its placement log gives its top; its
/// `gui: dots` line is the one whose dots sit just below that top (the
/// drill windows log theirs interleaved, and at their own `at:` places).
fn activityDot(content: []const u8, key: []const u8) ?[2]u32 {
    var top: ?u32 = null;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, content, at, "gui: placed y=")) |i| {
        const eol = std.mem.indexOfScalarPos(u8, content, i, '\n') orelse content.len;
        if ((parseAfter(content[i..eol], "h=") orelse 0) > 400) top = parseAfter(content[i..eol], "gui: placed y=");
        at = eol;
    }
    const y0 = top orelse return null;
    at = 0;
    while (std.mem.indexOfPos(u8, content, at, "gui: dots ")) |i| {
        const eol = std.mem.indexOfScalarPos(u8, content, i, '\n') orelse content.len;
        if (parseDot(content[0..eol], "close=")) |c| {
            if (c[1] > y0 and c[1] < y0 + 80) return parseDot(content[0..eol], key);
        }
        at = eol;
    }
    return null;
}

/// The scanout centre a GUI logged for tab `index` of strip `id` ("gui:
/// tab <id> <index> at X,Y"), or null if not present yet.
fn tabCenter(content: []const u8, id: []const u8, index: usize) ?[2]u32 {
    var kb: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "gui: tab {s} {d} at ", .{ id, index }) catch return null;
    const at = std.mem.lastIndexOf(u8, content, key) orelse return null;
    const seg = content[at + key.len ..];
    const comma = std.mem.indexOfScalar(u8, seg, ',') orelse return null;
    const x = std.fmt.parseInt(u32, seg[0..comma], 10) catch return null;
    var end = comma + 1;
    while (end < seg.len and seg[end] >= '0' and seg[end] <= '9') end += 1;
    const y = std.fmt.parseInt(u32, seg[comma + 1 .. end], 10) catch return null;
    return .{ x, y };
}

/// A closable tab's close glyph, from the `close=X,Y` its line carries.
fn tabClose(content: []const u8, id: []const u8, index: usize) ?[2]u32 {
    var kb: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "gui: tab {s} {d} at ", .{ id, index }) catch return null;
    const at = std.mem.lastIndexOf(u8, content, key) orelse return null;
    const eol = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
    const line = content[at..eol];
    const c = std.mem.indexOf(u8, line, "close=") orelse return null;
    const x = parseAfter(line[c..], "close=") orelse return null;
    const comma = std.mem.indexOfScalarPos(u8, line, c, ',') orelse return null;
    const y = parseAfter(line[comma..], ",") orelse return null;
    return .{ x, y };
}

/// The row index the Activity table last logged for `unit` ("activity:
/// row N <unit>"), scanning from the end so a re-sort's newer lines win.
fn activityRow(content: []const u8, unit: []const u8) ?u32 {
    var kb: [48]u8 = undefined;
    const suffix = std.fmt.bufPrint(&kb, " {s}", .{unit}) catch return null;
    var at = content.len;
    while (std.mem.lastIndexOf(u8, content[0..at], "activity: row ")) |i| {
        const eol = std.mem.indexOfScalarPos(u8, content, i, '\n') orelse content.len;
        const line = std.mem.trimEnd(u8, content[i..eol], "\r");
        if (std.mem.endsWith(u8, line, suffix)) return parseAfter(line, "activity: row ");
        at = i;
    }
    return null;
}

/// Press the titlebar at (fx, fy) and drag to (tx, ty) in scanout pixels,
/// stepping so the window (which follows the cursor) keeps it over the
/// grabbed titlebar the whole way. Scanout → absolute tablet inside.
fn dragScanout(q: *Qmp, fx: u32, fy: u32, tx: u32, ty: u32) bool {
    const ax = struct {
        fn f(v: u32, span: u64) u32 {
            return @intCast(@as(u64, v) * 32768 / span);
        }
    }.f;
    if (!q.sendPointer(ax(fx, scanout_w), ax(fy, scanout_h))) return false;
    if (!q.sendClick(true)) return false;
    const steps: i64 = 6;
    var i: i64 = 1;
    while (i <= steps) : (i += 1) {
        const x: i64 = @as(i64, fx) + @divTrunc((@as(i64, tx) - @as(i64, fx)) * i, steps);
        const y: i64 = @as(i64, fy) + @divTrunc((@as(i64, ty) - @as(i64, fy)) * i, steps);
        if (!q.sendPointer(ax(@intCast(x), scanout_w), ax(@intCast(y), scanout_h))) return false;
        sleepMs(140);
    }
    return q.sendClick(false);
}

/// Parse `gui: <title> moved to X,Y` (the last such line) into {X, Y}.
fn parseMovedTo(content: []const u8, title: []const u8) ?[2]u32 {
    var buf: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "gui: {s} moved to ", .{title}) catch return null;
    const at = std.mem.lastIndexOf(u8, content, key) orelse return null;
    const rest = content[at + key.len ..];
    const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    const x = std.fmt.parseInt(u32, rest[0..comma], 10) catch return null;
    const y = parseAfter(rest[comma..], ",") orelse return null;
    return .{ x, y };
}

/// Like parseDot, but the FIRST "gui: dots" line rather than the last —
/// so a two-window drill can read each window's origin.
fn parseDotFirst(content: []const u8, key: []const u8) ?[2]u32 {
    const at = std.mem.indexOf(u8, content, "gui: dots ") orelse return null;
    const end = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
    return parseDot(content[at..end], key);
}

/// The window-cascade drill: two windows both open where the compositor
/// centres them, so the second must be nudged off the first. Confirm they
/// landed at distinct origins (the bug had a new window open dead-on top of
/// an existing one, so it read as "only one window at a time"), then close
/// both by their traffic-light dots — the essential one ends the boot.
fn cascadeDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "gui: ready", 2, "the two windows never came up", spec, polls)) return false;
    sleepMs(300);
    const content = readLog(log_path);
    const first = parseDotFirst(content, "close=") orelse {
        reportFailure(spec.name, "could not parse the first window's origin", log_path);
        return false;
    };
    const second = parseDot(content, "close=") orelse {
        reportFailure(spec.name, "could not parse the second window's origin", log_path);
        return false;
    };
    // A titlebar's worth of separation in at least one axis: the two must
    // not sit dead-on top of each other.
    const dx = if (first[0] > second[0]) first[0] - second[0] else second[0] - first[0];
    const dy = if (first[1] > second[1]) first[1] - second[1] else second[1] - first[1];
    if (dx < 24 and dy < 24) {
        reportFailure(spec.name, "two centred windows opened almost on top of each other (no cascade) — one hides the other", log_path);
        return false;
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // Close both by their close dots (top one first); whichever is the
    // essential unit ends the boot.
    if (!clickScanout(&q, second[0], second[1])) {
        reportFailure(spec.name, "QMP could not click the top window's close dot", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "win-mid: closed", 1, "the close dot did not close the window", spec, polls)) return false;
    sleepMs(300);
    _ = clickScanout(&q, first[0], first[1]);
    return true;
}

/// Exercise native editing through real keyboard events, then reopen the
/// saved file and compare its digest against the exact intended UTF-8 bytes.
fn editorDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "editor: document clients reclaimed; unselected save denied", 1, "selected-document authority or client cleanup probe failed", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: ready", 1, "the editor never rendered", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch return sfail(spec, log_path, "connect editor QMP");
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const Frame = struct {
        fn read(path: []const u8) ?[5]u32 {
            return frameAfter(path, "editor: frame ");
        }
    };
    const original = Frame.read(log_path) orelse return false;
    // The title row holds the documents' tabs (the window's header): the
    // spot to click is the one the Editor says no tab takes.
    const grab = grabAfter(log_path, "editor: frame ") orelse return sfail(spec, log_path, "the Editor's frame line has no grab=");
    const tx = grab[0];
    const ty = grab[1];
    if (!clickScanout(&q, tx, ty)) return false;
    sleepMs(500); // Isolated title clicks must not zoom.
    if (countOccurrences(readLog(log_path), "editor: frame ") != 1) return sfail(spec, log_path, "single title click maximized Editor");
    if (!clickScanout(&q, tx, ty) or !clickScanout(&q, tx, ty)) return false;
    if (!try waitLogN(log_path, "maximized=true", 1, "title double click did not maximize Editor", spec, polls)) return false;
    sleepMs(120);
    const expanded = Frame.read(log_path) orelse return false;
    if (expanded[0] != 0 or expanded[2] != screenW() or expanded[3] <= original[3]) return sfail(spec, log_path, "title maximize did not fill work area");
    _ = q.screendump(check_dir ++ "/editor-flush-maximized.ppm");
    const egrab = grabAfter(log_path, "editor: frame ") orelse return sfail(spec, log_path, "the maximized Editor's frame line has no grab=");
    if (!clickScanout(&q, egrab[0], egrab[1]) or !clickScanout(&q, egrab[0], egrab[1])) return false;
    if (!try waitLogN(log_path, "maximized=false", 2, "title double click did not restore Editor", spec, polls)) return false;
    const restored = Frame.read(log_path) orelse return false;
    if (!std.mem.eql(u32, &original, &restored)) return sfail(spec, log_path, "title restore lost original geometry");
    sleepMs(120);
    _ = q.screendump(check_dir ++ "/editor-flush-restored.ppm");
    const rounded = readPpm(check_dir ++ "/editor-flush-restored.ppm") orelse return sfail(spec, log_path, "read rounded Editor screenshot");
    if (rounded.w != screenW() or rounded.h != screenH()) return sfail(spec, log_path, "unexpected Editor screenshot dimensions");
    const ground = pixelAt(rounded, original[0] -| 1, original[1]);
    for ([_][2]usize{ .{ original[0], original[1] }, .{ original[0] + original[2] - 1, original[1] }, .{ original[0], original[1] + original[3] - 1 }, .{ original[0] + original[2] - 1, original[1] + original[3] - 1 } }) |corner| {
        if (!std.mem.eql(u8, &ground, &pixelAt(rounded, corner[0], corner[1]))) return sfail(spec, log_path, "rounded corner did not reveal desktop");
    }
    if (std.mem.eql(u8, &ground, &pixelAt(rounded, original[0] + original[2] / 2, original[1]))) return sfail(spec, log_path, "rounded frame lost its top border");
    // Cancel an initial Open before a document exists; the broker must return
    // focus and leave the new buffer usable.
    if (!q.chord("meta_l", "o")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", 1, "initial Open did not render", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-open-picker.ppm");
    if (!q.sendKey("esc")) return false;
    sleepMs(150);
    const expected = "Moss editor\nsecond line";
    if (!q.typeText("Moss editor") or !q.sendKey("ret") or !q.typeText("second line")) return false;
    sleepMs(200);
    // Cut, undo, redo, undo must restore the complete multiline document.
    for ([_][]const u8{ "a", "c", "x", "z" }) |key| {
        if (!q.chord("meta_l", key)) return false;
        sleepMs(100);
    }
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    if (!q.chord("meta_l", "z")) return false;
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    sleepMs(100);
    if (!q.chord("meta_l", "z")) return false;
    sleepMs(150);
    _ = q.screendump(check_dir ++ "/editor-editing.ppm");
    if (!q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "chooser: save dialog", 1, "Save dialog did not open", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-save-picker.ppm");
    if (!q.chord("meta_l", "a") or !q.typeText("editor-test.txt") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "editor: saved", 1, "editor did not save the new document", spec, polls)) return false;
    if (!q.chord("meta_l", "n")) return false;
    sleepMs(100);
    if (!q.chord("meta_l", "o")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", 2, "Open dialog did not open", spec, polls)) return false;
    if (!q.chord("meta_l", "a") or !q.typeText("editor-test.txt") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "editor: loaded", 1, "editor did not reopen the saved document", spec, polls)) return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(expected, &digest, .{});
    const digest_log = try std.fmt.allocPrint(gpa, "editor: digest {s}", .{std.fmt.bytesToHex(digest, .lower)});
    defer gpa.free(digest_log);
    if (!try waitLogN(log_path, digest_log, 1, "saved document bytes differed after reopening", spec, polls)) return false;
    // A `.txt` is drawn in the body ink alone: no syntax colouring.
    if (!try waitEditorInk(log_path, "plain", "editor-test.txt", 1, 1, "a .txt document was drawn in more than the body ink", spec, polls)) return false;
    // Search selects the actual matching text; Escape returns to editing.
    if (!q.chord("meta_l", "f") or !q.typeText("second") or !q.sendKey("ret")) return false;
    sleepMs(150);
    _ = q.screendump(check_dir ++ "/editor-find.ppm");
    if (!q.sendKey("esc")) return false;
    // Save As to an existing file is a separate user decision. Cancelling
    // it must preserve the original selected-document authority.
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    if (!q.chord("meta_l", "s")) return false;
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    if (!try waitLogN(log_path, "chooser: save dialog", 2, "Save As did not render", spec, polls)) return false;
    // A folder made from the dialog: back one stop from the name is New
    // Folder; the name field is the folder's until Enter, and the
    // dialog is then inside it. Up, and round to the name again.
    if (!q.chord("shift", "tab") or !q.sendKey("ret") or !q.typeText("notes") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "chooser: folder created", 1, "the Save dialog did not make a folder", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-new-folder.ppm");
    if (!q.chord("shift", "tab") or !q.chord("shift", "tab") or !q.sendKey("ret") or !q.sendKey("tab") or !q.sendKey("tab")) return false;
    sleepMs(100);
    if (!q.chord("meta_l", "a") or !q.typeText("editor-test.txt") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "chooser: replace confirmation", 1, "existing file overwrite was not confirmed", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-replace-picker.ppm");
    if (!q.sendKey("esc")) return false;
    sleepMs(100);
    if (!q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "editor: saved editor-test.txt", 2, "cancelled Save As lost original document authority", spec, polls)) return false;
    // New owns a separate tab and document authority: its first Save prompts
    // for a distinct name while the original stays open with its own history.
    if (!q.chord("meta_l", "n")) return false;
    sleepMs(100);
    if (!q.typeText("Separate document") or !q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "chooser: save dialog", 3, "new document reused an old save authority", spec, polls)) return false;
    if (!q.chord("meta_l", "a") or !q.typeText("editor-second.txt") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "editor: saved editor-second.txt", 1, "new document did not save separately", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-tabs.ppm");
    // Cut only the second document, switch away, save the original, then
    // return and undo the cut. This traverses real per-tab history and save
    // authority, rather than merely proving that tab labels change.
    if (!q.chord("meta_l", "a") or !q.chord("meta_l", "x")) return false;
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    if (!q.chord("ctrl", "tab")) return false;
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    sleepMs(150);
    if (!q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "editor: saved editor-test.txt", 3, "previous tab did not retain its save authority", spec, polls)) return false;
    if (!q.chord("ctrl", "tab")) return false;
    sleepMs(150);
    if (!q.chord("meta_l", "z") or !q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "editor: saved editor-second.txt bytes=17", 2, "returning tab lost its undo history or save authority", spec, polls)) return false;
    if (!q.chord("meta_l", "o")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", 3, "second document could not be reopened", spec, polls)) return false;
    if (!q.chord("meta_l", "a") or !q.typeText("editor-second.txt") or !q.sendKey("ret")) return false;
    var second_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("Separate document", &second_digest, .{});
    const second_log = try std.fmt.allocPrint(gpa, "editor: digest {s}", .{std.fmt.bytesToHex(second_digest, .lower)});
    defer gpa.free(second_log);
    if (!try waitLogN(log_path, second_log, 1, "tab switch or undo changed another document's bytes", spec, polls)) return false;
    if (!q.chord("meta_l", "w")) return false; // close only this clean duplicate
    sleepMs(150);
    if (!q.chord("meta_l", "o")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", 4, "original document could not be reopened", spec, polls)) return false;
    if (!q.chord("meta_l", "a") or !q.typeText("editor-test.txt") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, digest_log, 2, "new document overwrote the original", spec, polls)) return false;
    // Paste the copied document, then add a change and prove Cancel keeps
    // the window alive before explicitly discarding the unsaved revision.
    if (!q.chord("meta_l", "a") or !q.chord("meta_l", "v")) return false;
    sleepMs(100);
    if (!q.sendKey("end") or !q.typeText("!")) return false;
    if (!q.chord("meta_l", "w")) return false;
    sleepMs(200);
    _ = q.screendump(check_dir ++ "/editor-unsaved.ppm");
    if (!q.sendKey("esc")) return false;
    if (!try waitLogN(log_path, "editor: close cancelled", 1, "dirty close could not be cancelled", spec, polls)) return false;
    if (!q.chord("meta_l", "w")) return false;
    sleepMs(150);
    if (!q.sendKey("tab") or !q.sendKey("tab") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "editor: discarded", 1, "dirty close did not discard after confirmation", spec, polls)) return false;
    // medit's editing commands, end to end through the seat's chords: move
    // a line, duplicate it, replace every match from the replace field,
    // let a bracket bring its pair, and comment a line by the document's
    // name. The saved bytes are the proof.
    if (!q.chord("meta_l", "n")) return false;
    sleepMs(100);
    if (!q.typeText("one") or !q.sendKey("ret") or !q.typeText("two")) return false;
    sleepMs(100);
    if (!q.chord("alt", "up")) return false; // two / one
    sleepMs(100);
    if (!q.chord2("shift", "meta_l", "d")) return false; // two / two / one
    sleepMs(100);
    if (!q.chord2("alt", "meta_l", "f") or !q.typeText("two") or !q.sendKey("tab") or !q.typeText("x(y")) return false;
    sleepMs(100);
    _ = q.screendump(check_dir ++ "/editor-replace.ppm");
    if (!q.chord("meta_l", "ret")) return false;
    if (!try waitLogN(log_path, "editor: replaced 2", 1, "Replace All did not replace both matches", spec, polls)) return false;
    if (!q.sendKey("esc") or !q.chord("meta_l", "down")) return false;
    sleepMs(100);
    if (!q.typeText("(a")) return false; // one(a): the closer came with the opener
    sleepMs(100);
    if (!q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "chooser: save dialog", 4, "the line-commands document did not ask where to save", spec, polls)) return false;
    if (!q.chord("meta_l", "a") or !q.typeText("editor-lines.msh") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "editor: saved editor-lines.msh", 1, "the line-commands document did not save", spec, polls)) return false;
    if (!q.chord("meta_l", "slash")) return false; // # one(a), by the .msh name
    sleepMs(100);
    _ = q.screendump(check_dir ++ "/editor-lines.ppm");
    if (!q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "editor: saved editor-lines.msh", 2, "the commented document did not save", spec, polls)) return false;
    // The tab that saved it was checked too (it is an `.msh` from its
    // first save): the reopened one's marks are counted from here.
    const underlined_before = std.mem.count(u8, readLog(log_path), "editor: underlines 1 editor-lines.msh");
    if (!q.chord("meta_l", "o")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", 5, "the line-commands document could not be reopened", spec, polls)) return false;
    if (!q.chord("meta_l", "a") or !q.typeText("editor-lines.msh") or !q.sendKey("ret")) return false;
    var lines_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("x(y\nx(y\n# one(a)", &lines_digest, .{});
    const lines_log = try std.fmt.allocPrint(gpa, "editor: digest {s}", .{std.fmt.bytesToHex(lines_digest, .lower)});
    defer gpa.free(lines_log);
    if (!try waitLogN(log_path, lines_log, 1, "move, duplicate, replace, pair or comment produced other bytes", spec, polls)) return false;
    // The reopened `.msh` is coloured by msh's own lexer: `x(y` is a
    // command, a bracket and a command, `# one(a)` a comment.
    if (!try waitEditorInk(log_path, "msh", "editor-lines.msh", 2, 12, "a .msh document was not drawn in syntax colours", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-syntax.ppm");
    // Diagnostics: the msh checker (its own domain, handed a copy of the
    // text after a pause in typing) finds `x(y` unclosed. Its `(` is
    // still open on the next line, so the whole document is one
    // statement and one problem, at the end of line 1.
    if (!try waitLogN(log_path, "editor: underlines 1 editor-lines.msh", underlined_before + 1, "the reopened document's problem was not underlined", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: problems 1 first=1:4 ')' expected", 1, "the checker did not find the unclosed `(`", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-diag.ppm");
    // F8 takes the caret to it; closing the bracket moves the problem to
    // line 2, and F8 again and a second `)` clear it.
    if (!q.sendKey("f8")) return false;
    if (!try waitLogN(log_path, "editor: problem 1/1 line 1", 1, "F8 did not go to the problem", spec, polls)) return false;
    if (!q.typeText(")")) return false;
    if (!try waitLogN(log_path, "editor: problems 1 first=2:4 ')' expected", 1, "the fixed line was not checked again after the pause", spec, polls)) return false;
    if (!q.sendKey("f8")) return false;
    if (!try waitLogN(log_path, "editor: problem 1/1 line 2", 1, "F8 did not go to the next problem", spec, polls)) return false;
    const clear_before = std.mem.count(u8, readLog(log_path), "editor: underlines 0 editor-lines.msh");
    if (!q.typeText(")")) return false;
    if (!try waitLogN(log_path, "editor: problems 0 editor-lines.msh", 1, "the fixed document still had a problem", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: underlines 0 editor-lines.msh", clear_before + 1, "a fixed problem was still underlined", spec, polls)) return false;
    // Two broken lines are two problems: one refusal spoils only its own
    // statement. Shift F8 from the end goes back to the second.
    if (!q.chord("meta_l", "down") or !q.sendKey("ret") or !q.typeText("let a = $b*2") or !q.sendKey("ret") or !q.typeText("let c = $d*3")) return false;
    if (!try waitLogN(log_path, "editor: problems 2 first=4:11 `*` needs a space", 1, "two broken lines were not two problems", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-diag2.ppm");
    if (!q.chord("shift", "f8")) return false;
    if (!try waitLogN(log_path, "editor: problem 2/2 line 5", 1, "Shift F8 did not go back to the second problem", spec, polls)) return false;
    // Taking both lines out clears them; the fixed document is saved so
    // the window closes without asking.
    if (!q.chord2("shift", "meta_l", "k")) return false;
    sleepMs(100);
    if (!q.chord2("shift", "meta_l", "k")) return false;
    if (!try waitLogN(log_path, "editor: problems 0 editor-lines.msh", 2, "deleting the broken lines did not clear their problems", spec, polls)) return false;
    if (!q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "editor: saved editor-lines.msh", 3, "the fixed document did not save", spec, polls)) return false;
    // A checker that faults costs no edit: the text is only ever lent to
    // it. A line the drill's checker faults on (its unit's arg) is typed
    // and left unsaved; the checker's domain dies on a real fault, the
    // Editor says checking stopped, takes more typing, and saves every
    // byte of it.
    const saved_bytes = blk: {
        const content = readLog(log_path);
        const key = "editor: saved editor-lines.msh bytes=";
        const at = std.mem.lastIndexOf(u8, content, key) orelse return sfail(spec, log_path, "no size for the saved document");
        const rest = content[at + key.len ..];
        var end: usize = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        break :blk std.fmt.parseInt(usize, rest[0..end], 10) catch return sfail(spec, log_path, "the saved size is not a number");
    };
    if (!q.chord("meta_l", "down") or !q.sendKey("ret") or !q.typeText("#!fault-drill")) return false;
    if (!try waitLogN(log_path, "mshcheck: faulting on purpose", 1, "the drill's checker did not fault", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: the msh checker is gone; it is asked for again at the next request", 1, "the Editor did not notice its checker was gone", spec, polls)) return false;
    if (!q.typeText(" ok")) return false;
    sleepMs(100);
    if (!q.chord("meta_l", "s")) return false;
    const after = try std.fmt.allocPrint(gpa, "editor: saved editor-lines.msh bytes={d}", .{saved_bytes + "\n#!fault-drill ok".len});
    defer gpa.free(after);
    if (!try waitLogN(log_path, after, 1, "an edit made around the checker's fault was lost", spec, polls)) return false;
    if (!try editorCompletion(spec, log_path, polls, &q)) return false;
    if (!try editorUnitFile(spec, log_path, polls, &q)) return false;
    // Cmd-W closes one document; the remaining clean tabs stay in the same
    // process until Shift-Cmd-W explicitly closes the complete window.
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    if (!q.chord("meta_l", "w")) return false;
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    return try waitLogN(log_path, "editor: exit", 1, "Close Window left the editor's other tabs running", spec, polls);
}

/// Completion in the Editor (ROADMAP's queued item 4, stage B): in a new
/// `.msh` document, a builtin, a name in scope and a program on the
/// store are each taken from the popup; the popup is seen at both text
/// scales; the drill's checker faults on a completion request, typing
/// goes on through it and the bytes saved are exact; and the next
/// request has init start a fresh checker, which answers.
fn editorCompletion(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    const base = readLog(log_path);
    const saves = countOccurrences(base, "chooser: save dialog");
    const opens = countOccurrences(base, "chooser: open dialog");
    const tabs = countOccurrences(base, "editor: tab ");
    const drawn = countOccurrences(base, "editor: popup drawn");
    const gone = countOccurrences(base, "editor: the msh checker is gone");
    // What the checker holds of the store is names: its own probe at
    // start found a manifest would not open and a folder would not be
    // derived, and the names were listed.
    const probe = "mshcheck: names-only store: open refused, derive refused, ";
    if (!try waitLogN(log_path, probe, 1, "the checker's store view was more than names (or was not given)", spec, polls)) return false;
    {
        const content = readLog(log_path);
        const at = std.mem.indexOf(u8, content, probe).? + probe.len;
        var end = at;
        while (end < content.len and std.ascii.isDigit(content[end])) end += 1;
        const listed = std.fmt.parseInt(usize, content[at..end], 10) catch 0;
        if (listed == 0) return sfail(spec, log_path, "the checker listed no programs on the store");
    }
    if (!q.chord("meta_l", "n")) return false;
    if (!try waitLogN(log_path, "editor: tab ", tabs + 1, "Cmd-N did not open a tab for the completion document", spec, polls)) return false;
    if (!q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "chooser: save dialog", saves + 1, "the completion document did not ask where to save", spec, polls)) return false;
    if (!q.chord("meta_l", "a") or !q.typeText("editor-complete.msh") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "editor: saved editor-complete.msh bytes=0", 1, "the completion document did not save", spec, polls)) return false;
    // A builtin: `fil` stands still, and the popup comes by itself.
    if (!q.typeText("let total = 1") or !q.sendKey("ret") or !q.typeText("fil")) return false;
    if (!try waitLogN(log_path, "first=filter:builtin prefix=fil", 1, "typing `fil` did not offer `filter`", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: popup drawn", drawn + 1, "the completion popup was not drawn", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-complete-1.0x.ppm");
    // The same popup at 1.5x and back (the drill's key: Ctrl-Space while
    // it is open, in the Editor's test mode only).
    if (!q.chord("ctrl", "spc")) return false;
    if (!try waitLogN(log_path, "editor: test scale 1.5", 1, "the drill could not set the text scale", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: popup drawn", drawn + 2, "the popup was not drawn again at 1.5x", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-complete-1.5x.ppm");
    if (!q.chord("ctrl", "spc")) return false;
    if (!try waitLogN(log_path, "editor: test scale 1.0", 1, "the drill could not set the text scale back", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: popup drawn", drawn + 3, "the popup was not drawn again at 1.0x", spec, polls)) return false;
    if (!q.sendKey("tab")) return false;
    if (!try waitLogN(log_path, "editor: completion accepted filter builtin", 1, "Tab did not take `filter`", spec, polls)) return false;
    // A name in scope, after `$`.
    if (!q.typeText(" $to")) return false;
    if (!try waitLogN(log_path, "editor: completion open 1 first=total:variable prefix=to", 1, "`$to` did not offer the `let` above it", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-complete-name.ppm");
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "editor: completion accepted total variable", 1, "Enter did not take `total`", spec, polls)) return false;
    // A program on the store, through the checker's names-only view.
    if (!q.sendKey("ret") or !q.typeText("run hel")) return false;
    if (!try waitLogN(log_path, "first=hello:program prefix=hel", 1, "`run hel` did not offer the store's `hello`", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-complete-program.ppm");
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "editor: completion accepted hello program", 1, "Enter did not take `hello`", spec, polls)) return false;
    // The checker faults on a completion request; typing goes on, and
    // what was typed is saved to the byte.
    if (!q.sendKey("ret") or !q.typeText("#!fault-complete")) return false;
    if (!try waitLogN(log_path, "mshcheck: faulting on purpose (the drill, completing)", 1, "the drill's checker did not fault while completing", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: the msh checker is gone", gone + 1, "the Editor did not notice its checker died while completing", spec, polls)) return false;
    if (!q.typeText(" ok") or !q.chord("meta_l", "s")) return false;
    const typed = "let total = 1\nfilter $total\nrun hello\n#!fault-complete ok";
    const saved_typed = try std.fmt.allocPrint(gpa, "editor: saved editor-complete.msh bytes={d}", .{typed.len});
    defer gpa.free(saved_typed);
    if (!try waitLogN(log_path, saved_typed, 1, "typing around the checker's fault was lost", spec, polls)) return false;
    // The line goes, and the next request has a fresh checker answer.
    if (!q.chord("shift", "home") or !q.sendKey("backspace") or !q.typeText("ec")) return false;
    if (!try waitLogN(log_path, "first=echo:builtin prefix=ec", 1, "completion did not come back with a fresh checker", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: the msh checker was started again", 1, "the Editor did not say its checker was back", spec, polls)) return false;
    if (!q.sendKey("ret") or !q.typeText(" done")) return false;
    if (!try waitLogN(log_path, "editor: completion accepted echo builtin", 1, "Enter did not take `echo`", spec, polls)) return false;
    if (!try editorLint(spec, log_path, polls, q)) return false;
    if (!q.chord("meta_l", "s")) return false;
    const final = "let total = 1\nfilter $total\nrun hello\necho done";
    const saved_final = try std.fmt.allocPrint(gpa, "editor: saved editor-complete.msh bytes={d}", .{final.len});
    defer gpa.free(saved_final);
    if (!try waitLogN(log_path, saved_final, 1, "the completed document did not save", spec, polls)) return false;
    if (!q.chord("meta_l", "o")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", opens + 1, "the completed document could not be reopened", spec, polls)) return false;
    if (!q.chord("meta_l", "a") or !q.typeText("editor-complete.msh") or !q.sendKey("ret")) return false;
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(final, &sum, .{});
    const digest_line = try std.fmt.allocPrint(gpa, "editor: digest {s}", .{std.fmt.bytesToHex(sum, .lower)});
    defer gpa.free(digest_line);
    return try waitLogN(log_path, digest_line, 1, "the completed document's bytes differed after reopening", spec, polls);
}

/// A unit file in the Editor (ROADMAP's queued item 4, stage C): saved
/// under a `conf/units/` folder (made from the Save dialog, inside the
/// home where no init reads it), it is checked and completed against the
/// unit table: a misspelt key is a problem naming the key meant, the key
/// is taken from the popup, the problem goes, and the document saved and
/// reopened has the bytes typed.
fn editorUnitFile(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    const base = readLog(log_path);
    const saves = countOccurrences(base, "chooser: save dialog");
    const opens = countOccurrences(base, "chooser: open dialog");
    const tabs = countOccurrences(base, "editor: tab ");
    const folders = countOccurrences(base, "chooser: folder created");
    if (!q.chord("meta_l", "n")) return false;
    if (!try waitLogN(log_path, "editor: tab ", tabs + 1, "Cmd-N did not open a tab for the unit file", spec, polls)) return false;
    if (!q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "chooser: save dialog", saves + 1, "the unit file did not ask where to save", spec, polls)) return false;
    // unitdrill/conf/units: each folder is New Folder (back one stop from
    // the name), its name, Enter; the dialog is then inside it.
    for ([_][]const u8{ "unitdrill", "conf", "units" }, 1..) |name, k| {
        if (!q.chord("shift", "tab") or !q.sendKey("ret") or !q.typeText(name) or !q.sendKey("ret")) return false;
        if (!try waitLogN(log_path, "chooser: folder created", folders + k, "the Save dialog did not make the unit file's folder", spec, polls)) return false;
    }
    if (!q.chord("meta_l", "a") or !q.typeText("probe.msh") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "editor: saved unitdrill/conf/units/probe.msh bytes=0", 1, "the unit file did not save under conf/units", spec, polls)) return false;
    // `{` pairs itself and Enter opens the block: four spaces a line.
    const zeros = countOccurrences(readLog(log_path), "editor: problems 0 probe.msh");
    if (!q.typeText("{") or !q.sendKey("ret") or !q.typeText("image: shell") or !q.sendKey("ret") or !q.typeText("esential: true")) return false;
    if (!try waitLogN(log_path, "editor: problems 1 first=3:5 `esential` is not a key of a unit file (init ignores it); did you mean `essential`?", 1, "a misspelt key in a unit file was not a problem naming the key meant", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-unit-problem.ppm");
    // The line again, its key from the popup.
    if (!q.chord("shift", "home") or !q.sendKey("backspace") or !q.typeText("ess")) return false;
    if (!try waitLogN(log_path, "editor: completion open 1 first=essential:key prefix=ess", 1, "`ess` in a unit file did not offer the key `essential`", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-unit-complete.ppm");
    if (!q.sendKey("tab")) return false;
    if (!try waitLogN(log_path, "editor: completion accepted essential key", 1, "Tab did not take the key `essential`", spec, polls)) return false;
    if (!q.typeText(": true")) return false;
    if (!try waitLogN(log_path, "editor: problems 0 probe.msh", zeros + 1, "the unit file's problem did not go once the key was right", spec, polls)) return false;
    if (!q.chord("meta_l", "s")) return false;
    const final = "{\n    image: shell\n    essential: true\n}";
    const saved = try std.fmt.allocPrint(gpa, "editor: saved unitdrill/conf/units/probe.msh bytes={d}", .{final.len});
    defer gpa.free(saved);
    if (!try waitLogN(log_path, saved, 1, "the unit file did not save what was typed", spec, polls)) return false;
    if (!q.chord("meta_l", "o")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", opens + 1, "the unit file could not be reopened", spec, polls)) return false;
    // The Open dialog starts at the home: the path from there.
    if (!q.chord("meta_l", "a") or !q.typeText("unitdrill/conf/units/probe.msh") or !q.sendKey("ret")) return false;
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(final, &sum, .{});
    const digest_line = try std.fmt.allocPrint(gpa, "editor: digest {s}", .{std.fmt.bytesToHex(sum, .lower)});
    defer gpa.free(digest_line);
    return try waitLogN(log_path, digest_line, 1, "the unit file's bytes differed after reopening", spec, polls);
}

/// The lint in the Editor (ROADMAP's queued item 4, stage D), in the
/// completion document before its last save (whose bytes and digest after
/// reopening then prove the lines went whole): two lines are added, an
/// unused `let` in a function (a warning, at its name) and an unbound
/// `$nme` (an error, at its own bytes, naming it); the marks are one of
/// each, F8 visits the warning and then the error, and taking the lines
/// out clears both.
fn editorLint(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    // Brackets pair as they are typed and a closer typed steps over its
    // pair, so the line is the bytes typed.
    if (!q.sendKey("ret") or !q.typeText("def greet [_who] { let spare = 1 }") or !q.sendKey("ret") or !q.typeText("echo $nme")) return false;
    if (!try waitLogN(log_path, "editor: problems 2 first=5:24 let spare is never used", 1, "an unused `let` in a function was not a problem at its name", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: marks errors=1 warnings=1 editor-complete.msh", 1, "the unbound name and the unused `let` were not one error and one warning", spec, polls)) return false;
    // Each where it is, naming what: `spare` at its name on line 5,
    // `$nme` from its dollar sign on line 6.
    if (!try waitLogN(log_path, "editor: mark 5:24-29 warning let spare is never used", 1, "the unused `let` was not a warning at its name", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: mark 6:6-10 error $nme is not bound anywhere in scope", 1, "the unbound `$nme` was not an error at its own bytes naming it", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-lint.ppm");
    // F8 from the end goes round to the warning, then to the error.
    if (!q.sendKey("f8")) return false;
    if (!try waitLogN(log_path, "editor: problem 1/2 line 5 warning", 1, "F8 did not go to the warning", spec, polls)) return false;
    if (!q.sendKey("f8")) return false;
    if (!try waitLogN(log_path, "editor: problem 2/2 line 6 error", 1, "F8 did not go on to the error", spec, polls)) return false;
    // The caret is on the error's line: it goes, then the warning's.
    const zeros = countOccurrences(readLog(log_path), "editor: problems 0 editor-complete.msh");
    if (!q.chord2("shift", "meta_l", "k")) return false;
    sleepMs(100);
    if (!q.chord2("shift", "meta_l", "k")) return false;
    return try waitLogN(log_path, "editor: problems 0 editor-complete.msh", zeros + 1, "taking the two lines out did not clear their problems", spec, polls);
}

/// Poll until the Editor's latest `editor: ink syntax=S colours=N TITLE`
/// line (logged when a frame's set of text inks changes) names `syntax`
/// and `title` with N in `lo..hi`: how many colours the document's text
/// was drawn in, outside any selection.
fn waitEditorInk(log_path: []const u8, syntax: []const u8, title: []const u8, lo: usize, hi: usize, why: []const u8, spec: Spec, polls: *u64) !bool {
    const prefix = "editor: ink syntax=";
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.lastIndexOf(u8, content, prefix)) |at| {
            const rest = content[at + prefix.len ..];
            const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
            var words = std.mem.tokenizeScalar(u8, std.mem.trimEnd(u8, line, "\r"), ' ');
            const s = words.next() orelse "";
            const colours = if (words.next()) |w| (if (std.mem.startsWith(u8, w, "colours=")) std.fmt.parseInt(usize, w["colours=".len..], 10) catch null else null) else null;
            const t = words.rest();
            if (std.mem.eql(u8, s, syntax) and std.mem.eql(u8, t, title)) if (colours) |c| if (c >= lo and c <= hi) return true;
        }
        if ((spec.panic_is_failure and std.mem.indexOf(u8, content, "KERNEL PANIC") != null) or overdue(spec, n)) {
            reportFailure(spec.name, why, log_path);
            return false;
        }
    }
}

/// What one workload of the gfx drill cost: the compositor's `gfx: burst`
/// lines and the windows' `wf: frame` lines (and the Terminal's `term:
/// burst`) logged after `mark`, summed.
const GfxCost = struct {
    bursts: u64 = 0,
    frames: u64 = 0,
    full: u64 = 0,
    composed: u64 = 0,
    ground: u64 = 0,
    blitted: u64 = 0,
    shipped: u64 = 0,
    commits_rect: u64 = 0,
    commits_whole: u64 = 0,
    compose_us: u64 = 0,
    ship_us: u64 = 0,
    wf_frames: u64 = 0,
    wf_changed: u64 = 0,
    wf_render_us: u64 = 0,
    term_cells: u64 = 0,
    term_rows: u64 = 0,
};

fn gfxField(line: []const u8, key: []const u8) u64 {
    const at = std.mem.indexOf(u8, line, key) orelse return 0;
    var i = at + key.len;
    var v: u64 = 0;
    while (i < line.len and line[i] >= '0' and line[i] <= '9') : (i += 1) v = v * 10 + (line[i] - '0');
    return v;
}

fn gfxCost(log_path: []const u8, mark: usize) GfxCost {
    const content = readLog(log_path);
    var c: GfxCost = .{};
    var lines = std.mem.splitScalar(u8, content[@min(mark, content.len)..], '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "gfx: burst frames=")) |at| {
            const l = line[at..];
            c.bursts += 1;
            c.frames += gfxField(l, "frames=");
            c.full += gfxField(l, "full=");
            c.composed += gfxField(l, "composed=");
            c.ground += gfxField(l, "ground=");
            c.blitted += gfxField(l, "blitted=");
            c.shipped += gfxField(l, "shipped=");
            c.commits_rect += gfxField(l, "commits=");
            if (std.mem.indexOf(u8, l, "commits=")) |ci| {
                if (std.mem.indexOfScalarPos(u8, l, ci, '/')) |slash| c.commits_whole += gfxField(l[slash..], "/");
            }
            c.compose_us += gfxField(l, "compose_us=");
            c.ship_us += gfxField(l, "ship_us=");
        } else if (std.mem.indexOf(u8, line, "wf: frame surface=")) |at| {
            const l = line[at..];
            c.wf_frames += 1;
            c.wf_changed += gfxField(l, "changed=");
            c.wf_render_us += gfxField(l, "render_us=");
        } else if (std.mem.indexOf(u8, line, "term: burst ")) |at| {
            const l = line[at..];
            // "... {rows} rows {cells} cells drawn ..."
            if (std.mem.indexOf(u8, l, " rows ")) |ri| {
                var j = ri;
                while (j > 0 and l[j - 1] >= '0' and l[j - 1] <= '9') j -= 1;
                c.term_rows += gfxField(l[j..], "");
                c.term_cells += gfxField(l[ri..], " rows ");
            }
        }
    }
    return c;
}

/// A workload's cost against its bounds: no whole-screen recompose, and
/// no more pixels composed than `max_composed` (a drill's 1280x1024
/// screen; the bar's clock may tick inside any of them).
fn gfxBound(spec: Spec, log_path: []const u8, name: []const u8, c: GfxCost, max_composed: u64) bool {
    if (c.full == 0 and c.composed <= max_composed) return true;
    var buf: [200]u8 = undefined;
    const why = std.fmt.bufPrint(&buf, "{s} cost more than it should: {d} whole-screen recomposes, {d} px composed (at most {d})", .{ name, c.full, c.composed, max_composed }) catch "a workload cost more than it should";
    reportFailure(spec.name, why, log_path);
    return false;
}

/// Wait for the drawing a workload set off to finish: a burst ends 300 ms
/// after its last frame, and is then said.
fn gfxSettle() void {
    sleepMs(1200);
}

fn gfxReport(name: []const u8, c: GfxCost) void {
    var line: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&line, "gfx-table: {s}: frames={d} full={d} composed={d} ground={d} blitted={d} shipped={d} commits={d}/{d} compose_us={d} ship_us={d} wf_frames={d} wf_changed={d} wf_render_us={d} term_rows={d} term_cells={d}\n", .{
        name,         c.frames,  c.full,      c.composed,   c.ground,       c.blitted,   c.shipped,    c.commits_rect, c.commits_whole,
        c.compose_us, c.ship_us, c.wf_frames, c.wf_changed, c.wf_render_us, c.term_rows, c.term_cells,
    }) catch return;
    const f = cwd.createFile(io, check_dir ++ "/gfx-table.txt", .{ .truncate = false }) catch return;
    defer f.close(io);
    const end = f.length(io) catch 0;
    f.writePositionalAll(io, s, end) catch {};
}

/// The drawing drill (`gfx`): alice's desktop with every drawing unit
/// tallying (`debug=gfx`). One workload at a time — the desktop idle with
/// its clock, the pointer swept across it, keys typed into the Terminal
/// and the Editor, the Terminal scrolling, a notice's banner, a window
/// dragged, Alt-Tab, a Settings tab, a list scrolled in Files, the bell's
/// list — each followed by the compositor's own check that partial
/// updates left no stale pixel (the spec's `absent`). What each cost is
/// written to zig-out/check/gfx-table.txt, and the counts that must stay
/// small are asserted.
fn gfxDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    cwd.deleteFile(io, check_dir ++ "/gfx-table.txt") catch {};
    if (!try desktopSignIn(spec, log_path, polls, &q, "alice", "alice-pass")) return false;
    if (!try waitLogN(log_path, "topbar: ready", 1, "the desktop top bar never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: ready", 1, "the desktop dock never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: item 5 cx=", 1, "the dock never logged its pills", spec, polls)) return false;
    // Park the pointer in a corner of the empty desktop, and let the
    // session's first frames settle.
    _ = moveScanout(&q, 1200, 500);
    sleepMs(2500);

    // 1. Idle: the bar's clock, three seconds.
    var mark = readLog(log_path).len;
    sleepMs(3000);
    const idle = gfxCost(log_path, mark);
    gfxReport("idle-3s", idle);
    // Three ticks of the clock: what changed in the bar, not the bar.
    if (!gfxBound(spec, log_path, "the idle desktop", idle, 100_000)) return false;

    // 2. The pointer swept across the empty desktop: sixteen moves.
    mark = readLog(log_path).len;
    for (0..16) |i| {
        _ = moveScanout(&q, @intCast(300 + i * 50), @intCast(300 + i * 20));
        sleepMs(60);
    }
    gfxSettle();
    const sweep = gfxCost(log_path, mark);
    gfxReport("pointer-16-moves", sweep);
    // Each move: where the arrow was and where it is (11x16 each).
    if (!gfxBound(spec, log_path, "the pointer's moves", sweep, 80_000)) return false;

    // 3. Settings open (the dock), then a tab changed.
    const set = parseDockItem(readLog(log_path), 0) orelse return sfail(spec, log_path, "parse the Settings pill");
    if (!clickScanout(&q, set[0], set[1])) return sfail(spec, log_path, "click the Settings pill");
    if (!try waitLogN(log_path, "settings: admin=true", 1, "Settings did not open", spec, polls)) return false;
    sleepMs(2000);
    {
        // The second tab, by the last "gui: tab ID 1 at X,Y" said.
        var tab: ?[]const u8 = null;
        var tl = std.mem.splitScalar(u8, readLog(log_path), '\n');
        while (tl.next()) |l| {
            if (std.mem.indexOf(u8, l, "gui: tab ") != null and std.mem.indexOf(u8, l, " 1 at ") != null) tab = l;
        }
        const tline = tab orelse return sfail(spec, log_path, "find the second Settings tab");
        const after = tline[std.mem.indexOf(u8, tline, " 1 at ").?..];
        const tx = parseAfter(after, " 1 at ") orelse return sfail(spec, log_path, "parse the tab");
        const ty = parseAfter(after, ",") orelse return sfail(spec, log_path, "parse the tab");
        mark = readLog(log_path).len;
        if (!clickScanout(&q, tx, ty)) return sfail(spec, log_path, "click a Settings tab");
        gfxSettle();
        const tab_cost = gfxCost(log_path, mark);
        gfxReport("settings-tab", tab_cost);
        if (!gfxBound(spec, log_path, "a Settings tab", tab_cost, 1_200_000)) return false;
    }

    // 4. The Terminal: keys typed, then output that scrolls.
    const terminal = parseDockItem(readLog(log_path), 3) orelse return sfail(spec, log_path, "parse the Terminal pill");
    if (!clickScanout(&q, terminal[0], terminal[1])) return sfail(spec, log_path, "launch the Terminal");
    if (!try waitLogN(log_path, "term: console up", 1, "the Terminal did not open", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: running terminal=true", 1, "the Terminal's shell did not start", spec, polls)) return false;
    sleepMs(1500);
    mark = readLog(log_path).len;
    if (!q.typeText("echo hello")) return sfail(spec, log_path, "type into the Terminal");
    gfxSettle();
    const term_keys = gfxCost(log_path, mark);
    gfxReport("terminal-10-keys", term_keys);
    // A key echoed is one row of the grid.
    if (!gfxBound(spec, log_path, "keys typed into the Terminal", term_keys, 500_000)) return false;
    mark = readLog(log_path).len;
    if (!q.sendKey("ret")) return sfail(spec, log_path, "press Enter in the Terminal");
    gfxSettle();
    mark = readLog(log_path).len;
    if (!q.typeText("range 0 80\n")) return sfail(spec, log_path, "type a long listing");
    sleepMs(1500);
    gfxSettle();
    const scrolled = gfxCost(log_path, mark);
    gfxReport("terminal-scroll-80-lines", scrolled);
    if (!gfxBound(spec, log_path, "the Terminal scrolling", scrolled, 1_500_000)) return false;
    // `bench script` from a person's Terminal: the bench program run as
    // the session's shell runs any program, its script domains spawned
    // on memory the Terminal lends it, its lines on this console.
    // One program of the suite (all of it is a minute under TCG).
    if (!q.typeText("bench script prop-mono\n")) return sfail(spec, log_path, "type bench script");
    if (!try waitLogN(log_path, " programs ran", 1, "bench script did not run from the Terminal", spec, polls)) {
        _ = q.screendump(check_dir ++ "/gfx-bench-script.ppm");
        return false;
    }
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/gfx-bench-script.ppm");
    if (std.mem.indexOf(u8, readLog(log_path), "bench: script prop-mono ") == null or std.mem.indexOf(u8, readLog(log_path), "bench: script prop-mono.js failed") != null) return sfail(spec, log_path, "a bench script failed");

    // 5. A notice's banner (posted from the Terminal's prompt).
    mark = readLog(log_path).len;
    if (!q.typeText("notice-send \"Drill\" \"A banner\"\n")) return sfail(spec, log_path, "post a notice");
    sleepMs(1500);
    gfxSettle();
    const banner = gfxCost(log_path, mark);
    gfxReport("banner", banner);
    if (!gfxBound(spec, log_path, "a notice's banner", banner, 3_000_000)) return false;
    sleepMs(6000); // the banner goes

    // 6. A window dragged by its title bar (the Terminal's, right of its dots).
    {
        const close = parseDot(readLog(log_path), "close=") orelse return sfail(spec, log_path, "parse the Terminal's dots");
        const fx = close[0] + 200;
        const fy = close[1];
        mark = readLog(log_path).len;
        if (!dragScanout(&q, fx, fy, fx + 120, fy + 60)) return sfail(spec, log_path, "drag the Terminal");
        gfxSettle();
        const drag = gfxCost(log_path, mark);
        gfxReport("drag-6-steps", drag);
        if (!gfxBound(spec, log_path, "the drag", drag, 4_000_000)) return false;
        // And back, so its dots are where it said they were.
        if (!dragScanout(&q, fx + 120, fy + 60, fx, fy)) return sfail(spec, log_path, "drag the Terminal back");
        gfxSettle();
    }

    // 7. Alt-Tab, twice (Settings to the front, then the Terminal).
    mark = readLog(log_path).len;
    if (!q.chord("alt", "tab")) return sfail(spec, log_path, "Alt-Tab");
    gfxSettle();
    const tab = gfxCost(log_path, mark);
    gfxReport("alt-tab", tab);
    // The window raised and the two windows' chrome, never the screen.
    if (!gfxBound(spec, log_path, "Alt-Tab", tab, 2_600_000)) return false;
    if (!q.chord("alt", "tab")) return sfail(spec, log_path, "Alt-Tab back");
    gfxSettle();

    // 8. The pointer swept over a window (hover).
    mark = readLog(log_path).len;
    for (0..16) |i| {
        _ = moveScanout(&q, @intCast(400 + i * 20), @intCast(400 + i * 10));
        sleepMs(60);
    }
    gfxSettle();
    const hover = gfxCost(log_path, mark);
    gfxReport("pointer-16-moves-over-windows", hover);
    if (!gfxBound(spec, log_path, "the pointer's moves over the windows", hover, 80_000)) return false;

    // 9. Close the Terminal (its shell first), then the Editor typed into.
    if (!q.typeText("exit\n")) return sfail(spec, log_path, "exit the Terminal's shell");
    if (!try waitLogN(log_path, "dock: running terminal=false", 1, "the Terminal's shell did not exit", spec, polls)) return false;
    {
        const close = parseDot(readLog(log_path), "close=") orelse return sfail(spec, log_path, "parse the Terminal's close dot");
        if (!clickScanout(&q, close[0], close[1])) return sfail(spec, log_path, "close the Terminal");
        if (!try waitLogN(log_path, "term: window closed", 1, "the Terminal did not close", spec, polls)) return false;
    }
    sleepMs(800);
    const editor = parseDockItem(readLog(log_path), 4) orelse return sfail(spec, log_path, "parse the Editor pill");
    if (!clickScanout(&q, editor[0], editor[1])) return sfail(spec, log_path, "launch the Editor");
    if (!try waitLogN(log_path, "editor: ready", 1, "the Editor did not open", spec, polls)) return false;
    sleepMs(2000);
    mark = readLog(log_path).len;
    if (!q.typeText("hello world")) return sfail(spec, log_path, "type into the Editor");
    gfxSettle();
    const ed = gfxCost(log_path, mark);
    gfxReport("editor-11-keys", ed);
    if (!gfxBound(spec, log_path, "keys typed into the Editor", ed, 500_000)) return false;
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close the Editor's document");
    sleepMs(800);

    // 10. The bell's list, opened and closed.
    if (std.mem.lastIndexOf(u8, readLog(log_path), "topbar: button bell cx=")) |bell| {
        const content = readLog(log_path);
        const bx = parseAfter(content[bell..], "cx=") orelse return sfail(spec, log_path, "parse the bell");
        const by = parseAfter(content[bell..], "cy=") orelse return sfail(spec, log_path, "parse the bell");
        mark = readLog(log_path).len;
        if (!clickScanout(&q, bx, by)) return sfail(spec, log_path, "click the bell");
        gfxSettle();
        const bell_cost = gfxCost(log_path, mark);
        gfxReport("bell-list-open", bell_cost);
        if (!gfxBound(spec, log_path, "the bell's list", bell_cost, 2_000_000)) return false;
        _ = q.sendKey("esc");
        sleepMs(600);
    }

    // 11. Presses inside bursts of moves, on Settings (behind the
    // Editor): each press raises the window it lands on, which
    // recomposes that window while the pointer is between where the arrow
    // was shown and where the burst ends. Until 2026-12-11 that drew the
    // arrow at the in-between place, and the batch's end repaired only
    // where it had been shown and where it ended: the Pi's slow copy-out
    // made the batches long enough to leave arrows' pieces on the screen.
    // The self-check below (no "verify STALE") is the assertion.
    {
        var stab: ?[]const u8 = null;
        var tl = std.mem.splitScalar(u8, readLog(log_path), '\n');
        while (tl.next()) |l| {
            if (std.mem.indexOf(u8, l, "gui: tab ") != null and std.mem.indexOf(u8, l, " 1 at ") != null) stab = l;
        }
        if (stab) |tline| {
            const after = tline[std.mem.indexOf(u8, tline, " 1 at ").?..];
            const tx = parseAfter(after, " 1 at ") orelse return sfail(spec, log_path, "parse the tab");
            const ty = parseAfter(after, ",") orelse return sfail(spec, log_path, "parse the tab");
            for (0..4) |k| {
                const dx: u32 = @intCast(k * 7);
                _ = moveScanout(&q, tx + 300, ty + 200);
                sleepMs(300);
                // No waits from here to the release: one batch, as often
                // as the compositor is slower than the commands.
                _ = moveScanout(&q, tx + dx, ty);
                _ = q.sendClick(true);
                _ = moveScanout(&q, tx + dx + 40, ty + 30);
                _ = moveScanout(&q, tx + dx + 90, ty + 70);
                _ = q.sendClick(false);
                _ = moveScanout(&q, tx + dx + 140, ty + 110);
                sleepMs(400);
                // The Editor back in front, for the next press to raise.
                _ = q.chord("alt", "tab");
                sleepMs(400);
            }
            gfxSettle();
        }
    }

    return desktopLogout(spec, log_path, polls, &q);
}

/// The terminal drills' line of mixed text, as msh writes it (`\u{…}`:
/// QMP's keys type ASCII only): Latin with an accent, Korean, CJK, a
/// combining sequence, an emoji, a Devanagari word.
const mixed_msh = "caf\\u{e9} \\u{d55c}\\u{ad6d} \\u{4e2d}\\u{6587} e\\u{301} \\u{1f600} \\u{928}\\u{92e}\\u{938}\\u{94d}\\u{924}\\u{947}";

/// The desktop-terminal drill: a windowed terminal (term in the shared
/// frame) with a full msh behind it. Wait for the window, type a command
/// and then `exit` — the shell only exits cleanly if the keystrokes reached
/// it through the frame, so a clean shutdown asserts the whole
/// keyboard→terminal→shell path, not merely that a window opened.
/// The keyboard drill's host side (`keys`): the shell in the Terminal is
/// typed into on the six layouts the drill's settings give the seat
/// (us, de, fr, ru, il, in(deva)), each chosen by Control-Alt-Space from
/// US and back, and the shell's `log` says what reached it, byte for
/// byte: German's Y and Z, umlauts and a dead acute; AZERTY's letters, é
/// and a dead circumflex; Russian, Hebrew and Hindi Inscript. On the way:
/// the Compose key (Right Meta, o, e: œ), sticky keys (Shift tapped, then
/// a: A), a held key's repeats counted at the drill's rate (400 ms, then
/// every 50), Cmd on the key printed Z on AZERTY (Undo) and on the key at
/// US C on Russian (Copy, by its Latin companion), as keysvc says with
/// debug=keysvc. Then the keyboard service is stopped: the compositor
/// says the keyboard stopped, and the shell's own line ends the boot.
fn keysDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "term: console up", 1, "the terminal never wired to a shell", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: ready", 1, "the terminal window never rendered", spec, polls)) return false;
    if (!try waitLogN(log_path, "msh: up, serving the console", 1, "the shell never came up", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(600);
    const press = struct {
        fn keys(qq: *Qmp, list: []const []const u8) bool {
            for (list) |k| {
                if (!qq.sendKey(k)) return false;
                sleepMs(40);
            }
            return true;
        }
        fn hold(qq: *Qmp, k: []const u8, down: bool) bool {
            const cmd = std.fmt.allocPrint(gpa, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"events\":[{{\"type\":\"key\",\"data\":{{\"down\":{s},\"key\":{{\"type\":\"qcode\",\"data\":\"{s}\"}}}}}}]}}}}", .{ if (down) "true" else "false", k }) catch return false;
            return qq.execute(cmd);
        }
    };
    // US, the Compose key and sticky keys.
    if (!q.typeText("log \"us:hello")) return sfail(spec, log_path, "type on US");
    if (!press.keys(&q, &.{ "meta_r", "o", "e", "shift", "a" })) return sfail(spec, log_path, "Compose and sticky keys");
    if (!q.typeText("\"\n")) return sfail(spec, log_path, "end the US line");
    if (!try waitLogN(log_path, "us:hello\u{153}A", 1, "US, Compose (oe) or sticky Shift did not type hello\u{153}A", spec, polls)) return false;
    // Repeat: x held a second.
    if (!q.typeText("log \"r:")) return sfail(spec, log_path, "type the repeat line");
    if (!press.hold(&q, "x", true)) return sfail(spec, log_path, "hold x");
    sleepMs(1000);
    if (!press.hold(&q, "x", false)) return sfail(spec, log_path, "let x go");
    sleepMs(100);
    if (!q.typeText("\"\n")) return sfail(spec, log_path, "end the repeat line");
    if (!try waitLogN(log_path, "r:xx", 1, "a held key did not repeat", spec, polls)) return false;
    {
        const g = readLog(log_path);
        const at = std.mem.indexOf(u8, g, "r:xx").? + 2;
        var n: usize = 0;
        while (at + n < g.len and g[at + n] == 'x') n += 1;
        std.debug.print("keys: x held 1000 ms typed {d} times (delay 400, every 50: 14 expected)\n", .{n});
        if (n < 8 or n > 22) return sfail(spec, log_path, "a key held a second did not repeat at the configured rate");
    }
    const KeyStep = struct { tag: []const u8, name: []const u8, at: usize, keys: []const []const u8, want: []const u8, chord: ?[]const u8 = null, action: []const u8 = "" };
    const steps = [_]KeyStep{
        .{ .tag = "de", .name = "de", .at = 1, .keys = &.{ "y", "z", "bracket_left", "semicolon", "apostrophe", "equal", "e" }, .want = "de:zy\u{fc}\u{f6}\u{e4}\u{e9}" },
        .{ .tag = "fr", .name = "fr", .at = 2, .keys = &.{ "q", "w", "a", "2", "bracket_left", "e" }, .want = "fr:azq\u{e9}\u{ea}", .chord = "w", .action = "keysvc: key 17 made action 150" },
        .{ .tag = "ru", .name = "ru", .at = 3, .keys = &.{ "g", "h", "b", "d", "t", "n" }, .want = "ru:\u{43f}\u{440}\u{438}\u{432}\u{435}\u{442}", .chord = "c", .action = "keysvc: key 46 made action 147" },
        .{ .tag = "il", .name = "il", .at = 4, .keys = &.{ "a", "k", "u", "o" }, .want = "il:\u{5e9}\u{5dc}\u{5d5}\u{5dd}" },
        .{ .tag = "hi", .name = "in(deva)", .at = 5, .keys = &.{ "k", "f" }, .want = "hi:\u{915}\u{93f}" },
    };
    for (steps) |st| {
        var line: [32]u8 = undefined;
        if (!q.typeText(std.fmt.bufPrint(&line, "log \"{s}:", .{st.tag}) catch unreachable)) return sfail(spec, log_path, "type a line's start");
        for (0..st.at) |_| {
            if (!q.chord2("ctrl", "alt", "spc")) return sfail(spec, log_path, "press Control-Alt-Space");
            sleepMs(60);
        }
        var said: [64]u8 = undefined;
        if (!try waitLogN(log_path, std.fmt.bufPrint(&said, "keysvc: now typing {s}", .{st.name}) catch unreachable, 1, "Control-Alt-Space did not reach the layout", spec, polls)) return false;
        if (!press.keys(&q, st.keys)) return sfail(spec, log_path, "type on a layout");
        if (st.chord) |k| {
            if (!q.chord("meta_l", k)) return sfail(spec, log_path, "press a Command chord");
            if (!try waitLogN(log_path, st.action, 1, "a shortcut did not match by its printed letter", spec, polls)) return false;
        }
        for (0..6 - st.at) |_| {
            if (!q.chord2("ctrl", "alt", "spc")) return sfail(spec, log_path, "press Control-Alt-Space");
            sleepMs(60);
        }
        sleepMs(150);
        if (!q.typeText("\"\n")) return sfail(spec, log_path, "end a line");
        if (!try waitLogN(log_path, st.want, 1, "what a layout typed did not reach the shell", spec, polls)) return false;
    }
    // The keyboard service stopped: the keyboard is stopped, and said to
    // be (the compositor's line, the bar's notice); the compositor does
    // not start it (init refuses it a stopped service), and nothing else
    // reads the keyboard. The shell's line goes on without the keyboard
    // and starts it again (as init's restart budget would after a
    // death): the compositor takes the new instance, the bar says the
    // keyboard is back, and what is typed next reaches the shell.
    if (!q.typeText("stop keysvc; sleep 4000; start keysvc\n")) return sfail(spec, log_path, "stop the keyboard service");
    if (!try waitLogN(log_path, "comp: the keyboard service is not answering", 1, "the compositor did not say the keyboard stopped", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: the seat's keyboard stopped", 1, "the bar was not told the keyboard stopped", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: keyboard notice posted: The keyboard stopped", 1, "the bar did not post the keyboard's notice", spec, polls)) return false;
    // Typed while it is stopped: it goes nowhere.
    if (!q.typeText("log \"lost:typed\"\n")) return sfail(spec, log_path, "type while the keyboard is stopped");
    if (!try waitLogN(log_path, "comp: the keyboard service is back (a new instance)", 1, "the compositor did not take the restarted keyboard service", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: the seat's keyboard typing", 1, "the bar was not told the keyboard is back", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: keyboard notice posted: The keyboard is back", 1, "the bar did not post that the keyboard is back", spec, polls)) return false;
    sleepMs(300);
    if (!q.typeText("log \"back:typed\"; exit\n")) return sfail(spec, log_path, "type after the keyboard came back");
    if (!try waitLogN(log_path, "back:typed", 1, "typing did not resume after the keyboard service came back", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "lost:typed") != 0) return sfail(spec, log_path, "a key typed while the keyboard was stopped reached the shell");
    return true;
}

fn terminalDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "term: console up", 1, "the terminal never wired to a shell", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: ready", 1, "the terminal window never rendered", spec, polls)) return false;
    if (!try waitLogN(log_path, "term: fonts frame=true grid=true", 1, "terminal frame or grid fell back to bitmap fonts", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(600); // let msh print its banner + first prompt
    _ = q.screendump(check_dir ++ "/terminal-font-title.ppm");
    // A real command first (exercises the read path).
    if (!q.typeText("df")) {
        reportFailure(spec.name, "QMP could not type into the terminal", log_path);
        return false;
    }
    sleepMs(120);
    _ = q.sendKey("ret");
    sleepMs(400);
    // The history search lists its matches under the prompt: the shell
    // asks where the cursor is, the terminal says, and what is drawn
    // below the line being typed is taken away again when the search
    // ends. Ctrl-G leaves the line as it was.
    if (!q.chord("ctrl", "r")) return sfail(spec, log_path, "QMP could not press Ctrl-R");
    if (!try waitLogN(log_path, "term: said where the cursor is", 1, "the terminal did not answer the shell's question about its cursor", spec, polls)) return false;
    if (!q.typeText("d")) return sfail(spec, log_path, "QMP could not type into the search");
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/terminal-history-list.ppm");
    if (!q.chord("ctrl", "g")) return sfail(spec, log_path, "QMP could not press Ctrl-G");
    sleepMs(200);
    _ = q.screendump(check_dir ++ "/terminal-history-gone.ppm");
    // The drawing workloads whose cost the terminal tallies (one
    // `term: burst` line a burst, the boot saying debug=term): a table of
    // forty rows, then the history search over fifty lines with five
    // letters typed into it. The lines are read by whoever measures; the
    // drill asks only that each burst ended (the shell asked for a key).
    {
        if (!q.typeText("range 0 40 | map { { n: $it, name: \"row-entry\" } }\n")) return sfail(spec, log_path, "QMP could not type the table");
        sleepMs(2500);
        _ = q.screendump(check_dir ++ "/terminal-table.ppm");
        // A screen of mixed text (accents, Korean, CJK, a combining
        // sequence, an emoji, Devanagari), drawn and scrolled: what a
        // whole screen of it costs beside a screen of ASCII is read from
        // the `term: painted` lines.
        if (!q.typeText("range 0 40 | map { \"" ++ mixed_msh ++ " ${it}\" }\n")) return sfail(spec, log_path, "QMP could not type the mixed lines");
        sleepMs(2500);
        _ = q.screendump(check_dir ++ "/terminal-mixed.ppm");
        for (0..4) |_| {
            _ = q.sendKey("pgup");
            sleepMs(120);
        }
        for (0..4) |_| {
            _ = q.sendKey("pgdn");
            sleepMs(120);
        }
        if (!try mixedCells(&q, spec, log_path, polls)) return false;
    }
    {
        var n: usize = 1;
        var line: [32]u8 = undefined;
        while (n <= 50) : (n += 1) {
            const s = std.fmt.bufPrint(&line, "\"item {d}\"\n", .{n}) catch unreachable;
            if (!q.typeText(s)) return sfail(spec, log_path, "QMP could not type a history line");
            sleepMs(30);
        }
        sleepMs(300);
        if (!q.chord("ctrl", "r")) return sfail(spec, log_path, "QMP could not press Ctrl-R");
        sleepMs(300);
        if (!q.typeText("item1")) return sfail(spec, log_path, "QMP could not type into the search");
        sleepMs(600);
        _ = q.screendump(check_dir ++ "/terminal-history-50.ppm");
        if (!q.chord("ctrl", "g")) return sfail(spec, log_path, "QMP could not press Ctrl-G");
        sleepMs(300);
    }
    // Scrollback: fill well past the viewport with empty prompt lines, then
    // page up to the very top and page back down to following. The terminal
    // logs the view state on each scroll, so the markers prove it.
    var i: usize = 0;
    while (i < 90) : (i += 1) {
        _ = q.sendKey("ret");
        sleepMs(20);
    }
    sleepMs(200);
    var up: usize = 0;
    while (up < 24) : (up += 1) {
        _ = q.sendKey("pgup");
        sleepMs(60);
    }
    if (!try waitLogN(log_path, "term: scroll at-top", 1, "page up did not reach the top of the scrollback", spec, polls)) return false;
    var dn: usize = 0;
    while (dn < 24) : (dn += 1) {
        _ = q.sendKey("pgdn");
        sleepMs(60);
    }
    if (!try waitLogN(log_path, "term: scroll following", 1, "page down did not return to following the bottom", spec, polls)) return false;
    // Reflow: maximize the window by its green dot. The grid refits and the
    // scrollback re-wraps at the new width — the model, not the pixels, is
    // what survives, so paging to the top must still reach it.
    const maxdot = parseDot(readLog(log_path), "max=") orelse {
        reportFailure(spec.name, "could not parse the maximize dot", log_path);
        return false;
    };
    if (!clickScanout(&q, maxdot[0], maxdot[1])) {
        reportFailure(spec.name, "QMP could not click the maximize dot", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "term: reflow", 1, "maximizing did not reflow the grid", spec, polls)) return false;
    sleepMs(200);
    var up2: usize = 0;
    while (up2 < 24) : (up2 += 1) {
        _ = q.sendKey("pgup");
        sleepMs(60);
    }
    if (!try waitLogN(log_path, "term: scroll at-top", 2, "the scrollback did not survive the reflow", spec, polls)) return false;
    // Copy/paste: the view is at the top, so the banner is display row 1.
    // Drag-select it (auto-copies on release), then middle-click to paste
    // it back — the clipboard service carried the text out and back in.
    const g = readLog(log_path);
    const ox = parseGridField(g, "ox=") orelse return gridFail(spec, log_path);
    const oy = parseGridField(g, "oy=") orelse return gridFail(spec, log_path);
    const cw = parseGridField(g, "cw=") orelse return gridFail(spec, log_path);
    const ch = parseGridField(g, "ch=") orelse return gridFail(spec, log_path);
    const gcols = parseGridField(g, "cols=") orelse return gridFail(spec, log_path);
    const rowy = oy + ch + ch / 2; // centre of display row 1 (the banner)
    const x0 = ox + cw / 2;
    const x1 = ox + (gcols - 1) * cw;
    _ = moveScanout(&q, x0, rowy);
    _ = q.sendClick(true);
    _ = moveScanout(&q, (x0 + x1) / 2, rowy);
    _ = moveScanout(&q, x1, rowy);
    _ = q.sendClick(false);
    if (!try waitLogN(log_path, "term: copied", 2, "the drag-selection did not copy to the clipboard", spec, polls)) return false;
    _ = moveScanout(&q, x0, rowy);
    _ = q.sendButton("middle", true);
    _ = q.sendButton("middle", false);
    if (!try waitLogN(log_path, "term: pasted", 2, "middle-click did not paste the clipboard", spec, polls)) return false;
    const copied = parseNumAfter(readLog(log_path), "term: copied ") orelse 0;
    const pasted = parseNumAfter(readLog(log_path), "term: pasted ") orelse 0;
    if (copied == 0 or pasted != copied) {
        reportFailure(spec.name, "the pasted text did not match the copied selection", log_path);
        return false;
    }
    // The paste put the copied text into the shell's input line; clear it
    // with backspaces (typing snaps the view to the bottom), then exit
    // cleanly so the drill ends (closing the window instead would kill the
    // shell's console, which the profile treats as a crash and restarts).
    var bs: usize = 0;
    while (bs < pasted + 10) : (bs += 1) {
        _ = q.sendKey("backspace");
        sleepMs(10);
    }
    sleepMs(150);
    // Completion must reach msh: "exi" alone is not a command. Insert a
    // typo, move left, Delete it, then Tab-complete exit and execute it.
    // ("ex" no longer completes to one command: the exact numbers'
    // `exact`, `exact-sqrt`, ... begin with it too.)
    if (!q.typeText("exiz")) return sfail(spec, log_path, "type exit prefix");
    // Each navigation action expands to a console sequence and a redraw.
    // Pace the device injection so the QEMU keyboard queue can replenish.
    for ([_][]const u8{ "left", "delete", "tab" }) |key| {
        sleepMs(120);
        if (!q.sendKey(key)) return sfail(spec, log_path, "terminal navigation and completion");
    }
    sleepMs(120);
    _ = q.sendKey("ret");
    // The shell exits cleanly, its console (the terminal) dies, both tear
    // down, and systemDrill logs the PASS — which the generic watch awaits.
    return true;
}

/// The Terminal's cells for a line of mixed text, and the line editor
/// over them. `echo` prints the line; the Terminal says how it laid it
/// out (`term: line`, debug=term): a cell per cluster, two for a wide
/// one, a joined cluster marked `+`. Every cell that holds a character
/// must have ink in the screendump (nothing blank). Then the line is
/// copied by a drag, pasted after a typed `echo ` (QMP's keys type ASCII
/// only: the paste is how Unicode reaches the prompt), the caret moved
/// left over a Devanagari conjunct, an emoji and a combining sequence,
/// the combining sequence deleted whole, a wide character backspaced
/// whole, and the result echoed and checked the same way.
fn mixedCells(q: *Qmp, spec: Spec, log_path: []const u8, polls: *u64) !bool {
    // café 한국 中文 é(e + U+0301) 😀 नमस्ते: 23 cells.
    const first = "term: line cells=23 [1 1 1 1 1 2- 2- 1 2- 2- 1 1+ 1 2- 1 1 1 1+]";
    if (!q.typeText("echo \"" ++ mixed_msh ++ "\"\n")) return sfail(spec, log_path, "QMP could not type the mixed echo");
    if (!try waitLogN(log_path, first, 1, "the Terminal did not lay the mixed line out a cell per cluster", spec, polls)) return false;
    sleepMs(400);
    const g = readLog(log_path);
    const ox = parseGridField(g, "ox=") orelse return gridFail(spec, log_path);
    const oy = parseGridField(g, "oy=") orelse return gridFail(spec, log_path);
    const cw = parseGridField(g, "cw=") orelse return gridFail(spec, log_path);
    const ch = parseGridField(g, "ch=") orelse return gridFail(spec, log_path);
    const grows = parseGridField(g, "rows=") orelse return gridFail(spec, log_path);
    // The echoed line is the row above the prompt's (the screen is full).
    const rowy = oy + (grows - 2) * ch;
    if (!try inkInCells(q, "terminal-mixed-line.ppm", ox, rowy, cw, ch, "1111 2-2- 2-2- 1 2- 111", spec, log_path)) return false;
    // Copy it by a drag across its cells, past its end.
    _ = moveScanout(q, ox + cw / 2, rowy + ch / 2);
    _ = q.sendClick(true);
    _ = moveScanout(q, ox + 12 * cw, rowy + ch / 2);
    _ = moveScanout(q, ox + 24 * cw + cw / 2, rowy + ch / 2);
    _ = q.sendClick(false);
    if (!try waitLogN(log_path, "term: copied 47 bytes", 1, "the mixed line was not copied whole (47 bytes of UTF-8)", spec, polls)) return false;
    if (!q.typeText("echo ")) return sfail(spec, log_path, "QMP could not type echo");
    sleepMs(150);
    _ = q.sendButton("middle", true);
    _ = q.sendButton("middle", false);
    if (!try waitLogN(log_path, "term: pasted 47 bytes", 1, "the mixed line was not pasted", spec, polls)) return false;
    sleepMs(800);
    // Left over स्ते म न, a space, 😀, a space: before é; Delete takes
    // it whole. Left over a space and 文; Backspace takes 中 whole.
    const edits = [_][]const u8{ "left", "left", "left", "left", "left", "left", "left", "delete", "left", "left", "backspace" };
    for (edits) |k| {
        sleepMs(120);
        if (!q.sendKey(k)) return sfail(spec, log_path, "QMP could not edit the pasted line");
    }
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/terminal-mixed-edit.ppm");
    _ = q.sendKey("ret");
    // café 한국 文 😀 नमस्ते: echo joins its words with one space.
    const second = "term: line cells=19 [1 1 1 1 1 2- 2- 1 2- 1 2- 1 1 1 1+]";
    if (!try waitLogN(log_path, second, 1, "the edited line was not what moving and deleting by cluster leaves", spec, polls)) return false;
    sleepMs(400);
    return inkInCells(q, "terminal-mixed-edited.ppm", ox, rowy, cw, ch, "1111 2-2- 2- 2- 111", spec, log_path);
}

/// Screendump, then check that each character cell of a row has ink.
/// `layout` spells the row from its first column: a digit a cluster of
/// that many columns, `-` the right half of a wide one, a space an empty
/// cell.
fn inkInCells(q: *Qmp, name: []const u8, ox: u32, rowy: u32, cw: u32, ch: u32, layout: []const u8, spec: Spec, log_path: []const u8) !bool {
    var path_buf: [160]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ check_dir, name }) catch unreachable;
    if (!q.screendump(path)) return sfail(spec, log_path, "screendump of the mixed line");
    sleepMs(200);
    const img = readPpm(path) orelse return sfail(spec, log_path, "read the mixed line's screendump");
    for (layout, 0..) |t, col| {
        if (t == ' ' or t == '-') continue;
        const w: u32 = t - '0';
        var lit: usize = 0;
        var y: usize = rowy;
        while (y < rowy + ch and y < img.h) : (y += 1) {
            var x: usize = ox + @as(u32, @intCast(col)) * cw;
            while (x < ox + (@as(u32, @intCast(col)) + w) * cw and x < img.w) : (x += 1) {
                const o = (y * img.w + x) * 3;
                if (@as(u32, img.px[o]) + img.px[o + 1] + img.px[o + 2] > 300) lit += 1;
            }
        }
        if (lit < 3) {
            var why: [96]u8 = undefined;
            return sfail(spec, log_path, std.fmt.bufPrint(&why, "cell {d} of the mixed line is blank on screen ({s})", .{ col, name }) catch "a cell of the mixed line is blank");
        }
    }
    return true;
}

fn gridFail(spec: Spec, log_path: []const u8) bool {
    reportFailure(spec.name, "could not parse the terminal grid geometry", log_path);
    return false;
}

/// The titles of the windows Alt-Tab switched to after `from`, in order
/// (`comp: switch to X`), into `out`.
fn switchesAfter(content: []const u8, from: usize, out: [][]const u8) usize {
    const key = "comp: switch to ";
    var n: usize = 0;
    var at = from;
    while (std.mem.indexOfPos(u8, content, at, key)) |i| {
        const s = i + key.len;
        var e = std.mem.indexOfScalarPos(u8, content, s, '\n') orelse break;
        if (e > s and content[e - 1] == '\r') e -= 1;
        const title = content[s..e];
        if (n < out.len) {
            out[n] = if (std.mem.endsWith(u8, title, " (restored)")) title[0 .. title.len - 11] else title;
            n += 1;
        }
        at = e;
    }
    return n;
}

/// The Alt-Tab drill (`alttab`, the desktop's kernel with three windows:
/// Alpha, Beta and a third titled Window). Alt is held and Tab pressed
/// as a person does, and the compositor's lines are read: the first
/// Tab goes to the most recently used other window, and Alt let go
/// commits the walk (its line comes only then); a second Alt-Tab goes
/// back (most recent first, not round the ring); two Tabs reach the
/// third; Shift-Tab steps back, and the walk ends where Alt is let go.
fn alttabDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "gui: ready", 3, "the three windows never came up", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(800);
    const K = struct {
        fn key(qq: *Qmp, name: []const u8, down: bool) bool {
            const cmd = std.fmt.allocPrint(gpa, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"events\":[{{\"type\":\"key\",\"data\":{{\"down\":{s},\"key\":{{\"type\":\"qcode\",\"data\":\"{s}\"}}}}}}]}}}}", .{ if (down) "true" else "false", name }) catch return false;
            return qq.execute(cmd);
        }
        /// Alt held, a Tab (Shift-Tab where `back`) for each step, Alt
        /// let go; false if a walk was committed before Alt went up.
        fn walk(qq: *Qmp, path: []const u8, steps: []const bool) ?bool {
            const before = countOccurrences(readLog(path), "comp: walk committed on");
            if (!key(qq, "alt", true)) return null;
            sleepMs(80);
            for (steps) |back| {
                if (back and !key(qq, "shift", true)) return null;
                if (!key(qq, "tab", true) or !key(qq, "tab", false)) return null;
                if (back and !key(qq, "shift", false)) return null;
                sleepMs(250);
            }
            sleepMs(250);
            const held = countOccurrences(readLog(path), "comp: walk committed on") == before;
            if (!key(qq, "alt", false)) return null;
            return held;
        }
    };
    var names: [8][]const u8 = undefined;
    var commit: [64]u8 = undefined;
    // 1. One Alt-Tab: the most recent other window.
    var mark = readLog(log_path).len;
    var held = K.walk(&q, log_path, &.{false}) orelse return sfail(spec, log_path, "press Alt-Tab");
    if (!held) return sfail(spec, log_path, "the walk was committed before Alt was let go");
    if (!try waitLogN(log_path, "comp: walk committed on", 1, "letting Alt go did not commit the walk", spec, polls)) return false;
    if (switchesAfter(readLog(log_path), mark, &names) != 1) return sfail(spec, log_path, "one Tab was not one switch");
    const w1 = try gpa.dupe(u8, names[0]);
    // 2. Again: back to the window it came from (most recent first).
    mark = readLog(log_path).len;
    held = K.walk(&q, log_path, &.{false}) orelse return sfail(spec, log_path, "press Alt-Tab again");
    if (!held) return sfail(spec, log_path, "the second walk was committed before Alt was let go");
    if (!try waitLogN(log_path, "comp: walk committed on", 2, "the second walk was not committed", spec, polls)) return false;
    if (switchesAfter(readLog(log_path), mark, &names) != 1) return sfail(spec, log_path, "the second Alt-Tab was not one switch");
    const w0 = try gpa.dupe(u8, names[0]);
    if (std.mem.eql(u8, w0, w1)) return sfail(spec, log_path, "Alt-Tab twice did not go back to the first window");
    // 3. Two Tabs: the window last used, then the third (never used).
    mark = readLog(log_path).len;
    held = K.walk(&q, log_path, &.{ false, false }) orelse return sfail(spec, log_path, "press Alt-Tab-Tab");
    if (!held) return sfail(spec, log_path, "a two-step walk was committed before Alt was let go");
    if (!try waitLogN(log_path, "comp: walk committed on", 3, "the two-step walk was not committed", spec, polls)) return false;
    if (switchesAfter(readLog(log_path), mark, &names) != 2) return sfail(spec, log_path, "two Tabs were not two switches");
    if (!std.mem.eql(u8, names[0], w1)) return sfail(spec, log_path, "the first Tab did not go to the most recent other window");
    const w2 = try gpa.dupe(u8, names[1]);
    if (std.mem.eql(u8, w2, w0) or std.mem.eql(u8, w2, w1)) return sfail(spec, log_path, "the second Tab did not reach the third window");
    if (!try waitLogN(log_path, std.fmt.bufPrint(&commit, "comp: walk committed on {s}", .{w2}) catch unreachable, 1, "the walk was not committed where it ended", spec, polls)) return false;
    // 4. Recency now w2, w0, w1: Tab, Tab, Shift-Tab is w0, w1, w0, and
    // the walk ends on w0.
    mark = readLog(log_path).len;
    held = K.walk(&q, log_path, &.{ false, false, true }) orelse return sfail(spec, log_path, "press Alt-Tab-Tab-Shift-Tab");
    if (!held) return sfail(spec, log_path, "a walk with Shift was committed before Alt was let go");
    if (!try waitLogN(log_path, "comp: walk committed on", 4, "the walk with Shift was not committed", spec, polls)) return false;
    if (switchesAfter(readLog(log_path), mark, &names) != 3) return sfail(spec, log_path, "Tab, Tab, Shift-Tab were not three switches");
    if (!std.mem.eql(u8, names[0], w0) or !std.mem.eql(u8, names[1], w1) or !std.mem.eql(u8, names[2], w0)) {
        std.debug.print("[FAIL] {s}: walked {s}, {s}, {s}; recency said {s}, {s}, {s}\n", .{ spec.name, names[0], names[1], names[2], w0, w1, w0 });
        return sfail(spec, log_path, "the walk did not follow recency, or Shift did not step back");
    }
    {
        const c = readLog(log_path);
        const last = std.mem.lastIndexOf(u8, c, "comp: walk committed on ").?;
        const want = std.fmt.bufPrint(&commit, "comp: walk committed on {s}", .{w0}) catch unreachable;
        if (!std.mem.startsWith(u8, c[last..], want)) return sfail(spec, log_path, "the walk with Shift was not committed where it ended");
    }
    std.debug.print("alttab: recency {s}, {s}, {s}; walks as expected\n", .{ w0, w1, w2 });
    // Close the focused window, and the rest the same way, until the boot
    // ends (Alpha and Beta are essential).
    for (0..3) |_| {
        if (countOccurrences(readLog(log_path), "desktop-test: PASS") != 0) break;
        if (!q.chord("meta_l", "w")) break;
        sleepMs(1500);
    }
    return true;
}

/// The desktop-shell drill: two movable windows share one compositor.
/// Raise window A by clicking its titlebar (it opened beneath B), drag it
/// by the titlebar (the runtime asks the compositor to move its surface),
/// snap it to the edges, then close both by their red traffic-light dots —
/// move, raise, snap and close, the window-management foundation.
fn desktopDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    // Both windows must be up (each logs "gui: ready").
    if (!try waitLogN(log_path, "gui: ready", 2, "the two windows never came up", spec, polls)) return false;
    // The second window took focus when it opened, so the first dimmed its
    // chrome — the desktop's focus cue, driven by the compositor telling a
    // window it lost focus.
    if (!try waitLogN(log_path, "gui: unfocused", 1, "the window that lost focus was not told to dim", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // Alpha (320px) opened at (120,200), Beta at (560,240) — no overlap.
    // Its titlebar is its dots' row, the drag band right of the dots.
    // Click Alpha's titlebar to raise it above Beta (which opened later).
    const alpha = unitDots(readLog(log_path), "win-alpha") orelse return sfail(spec, log_path, "Alpha's traffic lights were not logged");
    const band = [2]u32{ alpha[4] + 75, alpha[5] };
    if (!clickScanout(&q, band[0], band[1])) {
        reportFailure(spec.name, "QMP could not click Alpha's titlebar", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "comp: surface raised", 1, "clicking a window did not raise it", spec, polls)) return false;
    sleepMs(300);
    // Drag Alpha's titlebar to a new spot.
    if (!dragScanout(&q, band[0], band[1], 500, 450)) {
        reportFailure(spec.name, "QMP could not drag Alpha", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "gui: Alpha moved to", 1, "dragging the titlebar did not move the window", spec, polls)) return false;
    sleepMs(300);
    // Alt-Tab: focus goes to Beta (now partly under Alpha) and Beta comes
    // to the front — a switch that only moved the keys left the window
    // typed into hidden behind the one in front.
    {
        const raised = countOccurrences(readLog(log_path), "comp: surface raised");
        if (!q.chord("alt", "tab")) return sfail(spec, log_path, "QMP could not press Alt-Tab");
        if (!try waitLogN(log_path, "comp: switch to Beta", 1, "Alt-Tab did not switch to Beta", spec, polls)) return false;
        if (!try waitLogN(log_path, "comp: surface raised", raised + 1, "Alt-Tab switched to Beta but did not bring it to the front", spec, polls)) return false;
        sleepMs(300);
        _ = q.screendump(check_dir ++ "/desktop-alt-tab.ppm");
    }
    // Window snapping: fling Alpha's titlebar to each screen edge and
    // confirm it tiles — left half, right half, and (the top) maximized.
    // After each snap the runtime re-logs the dots, so the next grab reads
    // the titlebar's new spot from `gui: dots close=`.
    {
        const Snap = struct { tx: u32, ty: u32, want: []const u8 };
        // Grab band: right of the three dots (x = close_x + 120), on the
        // titlebar row (close_y). Target: the named edge.
        const g0 = parseMovedTo(readLog(log_path), "Alpha") orelse return sfail(spec, log_path, "Alpha's position after the move was not logged");
        var grab_x: u32 = g0[0] + 150;
        var grab_y: u32 = g0[1] + 18;
        const steps = [_]Snap{
            .{ .tx = 6, .ty = 500, .want = "gui: snapped left" },
            .{ .tx = screenW() - 6, .ty = 500, .want = "gui: snapped right" },
            .{ .tx = screenW() / 2, .ty = 6, .want = "gui: maximized" },
        };
        for (steps) |s| {
            if (!dragScanout(&q, grab_x, grab_y, s.tx, s.ty)) {
                reportFailure(spec.name, "QMP could not drag Alpha to an edge", log_path);
                return false;
            }
            if (!try waitLogN(log_path, s.want, 1, "dragging to a screen edge did not snap the window", spec, polls)) return false;
            sleepMs(300);
            const dots = parseDot(readLog(log_path), "close=") orelse {
                reportFailure(spec.name, "could not read the snapped window's titlebar", log_path);
                return false;
            };
            grab_x = dots[0] + 120;
            grab_y = dots[1];
        }
    }
    // Close Alpha by its (snapped) red dot — re-read from the last dots line.
    const adot = parseDot(readLog(log_path), "close=") orelse return sfail(spec, log_path, "Alpha's traffic lights were not logged");
    if (!clickScanout(&q, adot[0], adot[1])) {
        reportFailure(spec.name, "QMP could not click Alpha's close box", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "win-alpha: closed", 1, "Alpha's close box did not close it", spec, polls)) return false;
    sleepMs(300);
    // Close Beta by its red dot (it never moved), where Beta said it is.
    const bdot = unitDots(readLog(log_path), "win-beta") orelse return sfail(spec, log_path, "Beta's traffic lights were not logged");
    if (!clickScanout(&q, bdot[0], bdot[1])) {
        reportFailure(spec.name, "QMP could not click Beta's close box", log_path);
        return false;
    }
    return waitLogN(log_path, "win-beta: closed", 1, "Beta's close box did not close it", spec, polls);
}

/// Parse `topbar: popup at X,Y ih=H n=N` (the dropdown geometry the runtime
/// logs when a menu opens) into {x, y, item_height, count}.
fn parsePopup(content: []const u8) ?[4]u32 {
    const key = "topbar: popup at ";
    const at = std.mem.lastIndexOf(u8, content, key) orelse return null;
    var rest = content[at + key.len ..];
    const eol = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    rest = rest[0..eol];
    if (rest.len > 0 and rest[rest.len - 1] == '\r') rest = rest[0 .. rest.len - 1];
    // "X,Y ih=H n=N"
    const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
    const x = std.fmt.parseInt(u32, rest[0..comma], 10) catch return null;
    const y = std.fmt.parseInt(u32, rest[comma + 1 .. sp], 10) catch return null;
    // Digits only: the line carries more fields after these (`level=`).
    const ih = parseAfter(rest, "ih=") orelse return null;
    const n = parseAfter(rest, " n=") orelse return null;
    return .{ x, y, ih, n };
}

/// The top-bar drill: enter the system menu with both keyboard shortcuts,
/// dismiss with Escape, then click its last item
/// ("Log Out") in the dropdown popup — proving the bar renders, the menu
/// opens a real popup surface, an item click fires `update`, and the bar
/// exits. The dropdown geometry the runtime logs makes the item click exact.
fn topbarDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "topbar: ready", 1, "the top bar never came up", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const popups = countOccurrences(readLog(log_path), "topbar: popup at");
    const dismissals = countOccurrences(readLog(log_path), "topbar: dismissed");
    if (!q.sendKey("f10")) return false;
    if (!try waitLogN(log_path, "topbar: popup at", popups + 1, "F10 did not open the system menu", spec, polls)) return false;
    if (!q.sendKey("esc")) return false;
    if (!try waitLogN(log_path, "topbar: dismissed", dismissals + 1, "Escape did not dismiss the system menu", spec, polls)) return false;
    if (!q.chord("ctrl", "f2")) return false;
    if (!try waitLogN(log_path, "topbar: popup at", popups + 2, "Control-F2 did not reopen the system menu", spec, polls)) return false;
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/menu-system-keyboard.ppm");
    // A menu longer than the room scrolls: Right moves to "Many" (41 rows),
    // End selects the last row and the popup scrolls to show it, Enter
    // selects it; the bar logs the selection.
    if (!q.sendKey("right")) return false;
    if (!try waitLogN(log_path, "topbar: popup at", popups + 3, "Right did not open the next menu", spec, polls)) return false;
    if (!q.sendKey("end")) return false;
    if (!try waitLogN(log_path, "topbar: scrolled first=", 1, "End did not scroll the long menu", spec, polls)) return false;
    sleepMs(200);
    _ = q.screendump(check_dir ++ "/menu-scrolled.ppm");
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "topbar: selected many Item 40", 1, "the scrolled selection did not fire", spec, polls)) return false;
    if (!q.chord("ctrl", "f2")) return false;
    if (!try waitLogN(log_path, "topbar: popup at", popups + 4, "Control-F2 did not reopen the system menu after the long menu", spec, polls)) return false;
    const item = popupItem(readLog(log_path), "Log Out") orelse {
        reportFailure(spec.name, "could not find the Log Out item", log_path);
        return false;
    };
    if (!clickScanout(&q, item[0], item[1])) {
        reportFailure(spec.name, "QMP could not click the Log Out item", log_path);
        return false;
    }
    return waitLogN(log_path, "topbar: exit note=logging out", 1, "selecting Log Out did not close the bar", spec, polls);
}

/// Parse `dock: item <i> cx=X cy=Y` (the pill centre the dock logs for the
/// click router) for a given item index. Returns { cx, cy }.
fn parseDockItem(content: []const u8, idx: usize) ?[2]u32 {
    var kb: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "dock: item {d} cx=", .{idx}) catch return null;
    const at = std.mem.lastIndexOf(u8, content, key) orelse return null;
    var rest = content[at + key.len ..];
    // A whole line only: the serial reaches the file a byte at a time,
    // and "cy=99" read before its last digit is a place off the dock.
    const eol = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
    rest = rest[0..eol];
    if (rest.len > 0 and rest[rest.len - 1] == '\r') rest = rest[0 .. rest.len - 1];
    // "X cy=Y …" — digits only, so the line may carry more after cy.
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
    const cx = std.fmt.parseInt(u32, rest[0..sp], 10) catch return null;
    const cy = parseAfter(rest, "cy=") orelse return null;
    return .{ cx, cy };
}

/// Pill `idx`'s place, waited for: at least `n` of its lines in the log
/// and the last one whole. The dock logs `dock: ready` and then a line
/// per pill, and a guest put off between the two (a loaded host) has
/// logged none of them yet when `ready` is in: the browser drill read the
/// log 500 ms after `ready` and found pills 0 and 1 of six (x86_64,
/// 2026-12-12, "could not parse the dock's Web pill").
fn waitDockItem(spec: Spec, log_path: []const u8, polls: *u64, idx: usize, n: usize, why: []const u8) !?[2]u32 {
    var kb: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "dock: item {d} cx=", .{idx}) catch unreachable;
    if (!try waitLogN(log_path, key, n, why, spec, polls)) return null;
    var k: u64 = 0;
    while (true) : (k += 1) {
        if (parseDockItem(readLog(log_path), idx)) |at| return at;
        if (overdue(spec, k)) {
            reportFailure(spec.name, why, log_path);
            return null;
        }
        sleepMs(poll_ms);
        polls.* += 1;
    }
}

/// The scanout centre of a traffic-light dot (`key` = "close=" / "min=" /
/// The u32 value after `key` (e.g. "ox=") in the LAST "term: grid" line.
fn parseGridField(content: []const u8, key: []const u8) ?u32 {
    const at = std.mem.lastIndexOf(u8, content, "term: grid ") orelse return null;
    var eol = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
    if (eol > at and content[eol - 1] == '\r') eol -= 1;
    const line = content[at..eol];
    const k_at = std.mem.indexOf(u8, line, key) orelse return null;
    var rest = line[k_at + key.len ..];
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    rest = rest[0..sp];
    return std.fmt.parseInt(u32, rest, 10) catch null;
}

/// The decimal number immediately after `prefix` (its last occurrence).
fn parseNumAfter(content: []const u8, prefix: []const u8) ?u64 {
    const at = std.mem.lastIndexOf(u8, content, prefix) orelse return null;
    const rest = content[at + prefix.len ..];
    var i: usize = 0;
    while (i < rest.len and rest[i] >= '0' and rest[i] <= '9') i += 1;
    if (i == 0) return null;
    return std.fmt.parseInt(u64, rest[0..i], 10) catch null;
}

/// The scanout centre of a traffic-light dot (`key` = "close=" / "min=" /
/// "max=") from the most recent "gui: dots close=X,Y min=X,Y max=X,Y" line.
fn parseDot(content: []const u8, key: []const u8) ?[2]u32 {
    const at = std.mem.lastIndexOf(u8, content, "gui: dots ") orelse return null;
    const line = content[at..];
    var eol = std.mem.indexOfScalar(u8, line, '\n') orelse line.len;
    if (eol > 0 and line[eol - 1] == '\r') eol -= 1; // a serial log ends lines CRLF
    const k_at = std.mem.indexOf(u8, line[0..eol], key) orelse return null;
    var rest = line[k_at + key.len .. eol];
    // "max=" is the last field (no trailing space), so bound it at the CR-
    // trimmed end; a mid-line field ("close="/"min=") ends at its space.
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    rest = rest[0..sp];
    const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    const x = std.fmt.parseInt(u32, rest[0..comma], 10) catch return null;
    const y = std.fmt.parseInt(u32, rest[comma + 1 ..], 10) catch return null;
    return .{ x, y };
}

/// The dock drill: a resident bottom dock launches app units. Click the
/// "Alpha" pill → the dock launches win-alpha through init → it opens its
/// own window; close that window; refocus the dock and press Escape to end
/// the session (the dock is essential, so the system shuts down clean).
fn dockDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "dock: ready", 1, "the dock never came up", spec, polls)) return false;
    const item = try waitDockItem(spec, log_path, polls, 0, 1, "could not parse the dock's first pill geometry") orelse return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // Click the first pill: the dock launches win-alpha through init.
    if (!clickScanout(&q, item[0], item[1])) {
        reportFailure(spec.name, "QMP could not click the Alpha pill", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "dock: activate win-alpha", 1, "clicking the pill did not launch the app", spec, polls)) return false;
    // The launched window comes up on the compositor.
    if (!try waitLogN(log_path, "gui: ready", 1, "the launched app never opened its window", spec, polls)) return false;
    sleepMs(500);
    // Close the launched window by its red traffic-light dot. win-alpha opens
    // at at:{x:120,y:200}; the close dot sits at (win_x+22, win_y+30).
    if (!clickScanout(&q, 120 + 22, 200 + 30)) {
        reportFailure(spec.name, "QMP could not click the launched window's close dot", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "win-alpha: closed", 1, "the launched window did not close", spec, polls)) return false;
    sleepMs(500);
    // Refocus the dock (a click on its empty left edge — no pill there) so
    // the keyboard goes to it, then Escape ends the session.
    _ = clickScanout(&q, 30, item[1]);
    sleepMs(300);
    if (!q.sendKey("esc")) {
        reportFailure(spec.name, "QMP could not send Escape to the dock", log_path);
        return false;
    }
    return waitLogN(log_path, "dock: exit", 1, "Escape did not end the dock session", spec, polls);
}

/// The USB drill's host side: once the driver has read the keyboard,
/// plug a tablet in, and once the driver has read that, pull it out.
/// The USB keyboard and mouse drill's host side: once each driver has
/// its device, the mouse is moved and its left button pressed, and
/// when the mice's driver has said both, `a` is typed, which the
/// keyboards' driver ends the boot on.
fn usbhidInject(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "usbhid: a keyboard, in its boot protocol", 1, "the keyboards' driver never started a keyboard", spec, polls)) return false;
    if (!try waitLogN(log_path, "usbhid: a mouse, in its boot protocol", 1, "the mice's driver never started a mouse", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"rel\",\"data\":{\"axis\":\"x\",\"value\":20}},{\"type\":\"rel\",\"data\":{\"axis\":\"y\",\"value\":10}}]}}")) {
        reportFailure(spec.name, "QMP could not move the mouse", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "usbhid: the pointer moved", 1, "the mouse's movement was not read", spec, polls)) return false;
    if (!q.sendButton("left", true) or !q.sendButton("left", false)) {
        reportFailure(spec.name, "QMP could not press the mouse's button", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "usbhid: the left button was pressed", 1, "the mouse's button was not read", spec, polls)) return false;
    if (!q.sendKey("a")) {
        reportFailure(spec.name, "QMP could not type a key", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "keysvc: the key a was typed", 1, "the typed key was not read", spec, polls)) return false;
    // The international and language keys: what QMP takes and what
    // QEMU's USB keyboard makes of them (said, not required: QEMU's
    // coverage of these is its own).
    for ([_][]const u8{ "ro", "yen", "henkan", "muhenkan", "lang1", "lang2" }) |k| {
        if (!q.sendKey(k)) std.debug.print("usbhid: QMP refused the qcode {s}\n", .{k});
        sleepMs(60);
    }
    sleepMs(300);
    {
        const g = readLog(log_path);
        for ([_][2][]const u8{ .{ "ro", "keysvc: key 89 arrived" }, .{ "yen", "keysvc: key 124 arrived" }, .{ "henkan", "keysvc: key 92 arrived" }, .{ "muhenkan", "keysvc: key 94 arrived" }, .{ "lang1", "keysvc: key 122 arrived" }, .{ "lang2", "keysvc: key 123 arrived" } }) |k| {
            std.debug.print("usbhid: qcode {s}: {s}\n", .{ k[0], if (std.mem.indexOf(u8, g, k[1]) != null) "arrived as its Linux code" else "did not arrive" });
        }
    }
    // Caps Lock: the seat's keyboard service lights the keyboard's light,
    // through the driver, by a SET_REPORT the keyboard takes.
    if (!q.sendKey("caps_lock")) {
        reportFailure(spec.name, "QMP could not press Caps Lock", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "usbhid: the lights were set (mask 3)", 1, "the keyboard's Caps Lock light was not set", spec, polls)) return false;
    // A key held: the device says it once; the seat's keyboard service
    // repeats it.
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"b\"}}}]}}")) {
        reportFailure(spec.name, "QMP could not hold a key", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "keysvc: the held key b repeated", 1, "a held key did not repeat", spec, polls)) return false;
    _ = q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"b\"}}}]}}");
    return true;
}

fn usbPlug(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "usb: ready", 1, "the USB driver never read the keyboard", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!q.execute("{\"execute\":\"device_add\",\"arguments\":{\"driver\":\"usb-tablet\",\"id\":\"plugged\",\"bus\":\"xhci.0\"}}")) {
        reportFailure(spec.name, "QMP could not plug a device in", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "usb: a second device was plugged in and read", 1, "the plugged-in device was not read", spec, polls)) return false;
    if (!q.execute("{\"execute\":\"device_del\",\"arguments\":{\"id\":\"plugged\"}}")) {
        reportFailure(spec.name, "QMP could not pull the device out", log_path);
        return false;
    }
    return true;
}

fn inputInject(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "input: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the input driver never became ready", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!q.sendKey("h") or !q.sendKey("i")) {
        reportFailure(spec.name, "QMP could not inject key presses", log_path);
        return false;
    }
    // Confirm the driver decoded the two presses to the right evdev
    // keycodes (KEY_H = 35, KEY_I = 23) before the boot ends.
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "input: key 35") != null and
            std.mem.indexOf(u8, content, "input: key 23") != null) return true;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the injected keys were not decoded (wanted codes 35 and 23)", log_path);
            return false;
        }
    }
}

/// The graphical seat's host side: once the session prints its prompt,
/// type a line on the (virtual) keyboard and confirm it travelled all the
/// way through — inputsvc decoded it, the terminal rendered it, and the
/// session read it back (the "gsh: line hi" marker) — then screendump and
/// confirm the terminal actually has glyphs on screen.
fn seatDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gsh: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the graphical session never started", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!q.sendKey("h") or !q.sendKey("i") or !q.sendKey("ret")) {
        reportFailure(spec.name, "QMP could not type the line", log_path);
        return false;
    }
    // The line crossed keyboard -> inputsvc -> terminal -> session.
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gsh: line hi") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the typed line did not reach the session", log_path);
            return false;
        }
    }
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    if (!q.screendump(ppm_path)) {
        reportFailure(spec.name, "QMP screendump failed", log_path);
        return false;
    }
    const img = readPpm(ppm_path) orelse {
        reportFailure(spec.name, "the screendump was not a readable image", log_path);
        return false;
    };
    // The terminal has glyphs on screen (white pixels in the top rows).
    var any_glyph = false;
    var y: usize = 0;
    while (y < 48 and y < img.h) : (y += 1) {
        var x: usize = 0;
        while (x < img.w) : (x += 1) {
            if (eqRgb(pixelAt(img, x, y), 0xFF, 0xFF, 0xFF)) any_glyph = true;
        }
    }
    if (!any_glyph) {
        reportFailure(spec.name, "the terminal showed no text", log_path);
        return false;
    }
    return true;
}

/// The real-msh seat's host side: once the shell is up on the graphical
/// console, type a command on the (virtual) keyboard and screendump to
/// confirm the terminal has the shell's output on screen, then type
/// `exit` — the shell reads it from the keyboard and exits, ending the
/// boot (the PASS), which proves the real shell read real keystrokes.
fn gseatDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "msh: up, serving the console") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "msh never came up on the graphical console", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!q.typeText("echo hi\n")) {
        reportFailure(spec.name, "QMP could not type a command", log_path);
        return false;
    }
    sleepMs(500); // let msh render the command and its output
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    if (!q.screendump(ppm_path)) {
        reportFailure(spec.name, "QMP screendump failed", log_path);
        return false;
    }
    const img = readPpm(ppm_path) orelse {
        reportFailure(spec.name, "the screendump was not a readable image", log_path);
        return false;
    };
    var any_glyph = false;
    var y: usize = 0;
    while (y < 64 and y < img.h) : (y += 1) {
        var x: usize = 0;
        while (x < img.w) : (x += 1) {
            if (eqRgb(pixelAt(img, x, y), 0xFF, 0xFF, 0xFF)) any_glyph = true;
        }
    }
    if (!any_glyph) {
        reportFailure(spec.name, "the shell rendered no text on the terminal", log_path);
        return false;
    }
    // `exit` typed on the keyboard: the real shell reads it and exits.
    if (!q.typeText("exit\n")) {
        reportFailure(spec.name, "QMP could not type exit", log_path);
        return false;
    }
    return true;
}

/// The compositor drill's host side: once the client's windows are up,
/// screendump and check that each region shows the right thing — window A
/// (red) where only A covers, window B (green) where only B covers, B
/// again in the overlap (it stacks on top), and the compositor's ground
/// where neither covers.
fn compScreendump(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "comp: surfaces up") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the compositor client never came up", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    if (!q.screendump(ppm_path)) {
        reportFailure(spec.name, "QMP screendump failed", log_path);
        return false;
    }
    const img = readPpm(ppm_path) orelse {
        reportFailure(spec.name, "the screendump was not a readable image", log_path);
        return false;
    };
    // A at (40,40)+300x200, B at (200,150)+300x200; B created later, so it
    // stacks on top in the overlap. Ground is 0x302820 (RGB of 0x202830).
    const checks = [_]struct { x: usize, y: usize, r: u8, g: u8, b: u8, what: []const u8 }{
        .{ .x = 60, .y = 60, .r = 0xCC, .g = 0x22, .b = 0x22, .what = "window A (red)" },
        .{ .x = 450, .y = 300, .r = 0x22, .g = 0xCC, .b = 0x22, .what = "window B (green)" },
        .{ .x = 250, .y = 200, .r = 0x22, .g = 0xCC, .b = 0x22, .what = "the overlap (B on top)" },
        .{ .x = 600, .y = 50, .r = 0x20, .g = 0x28, .b = 0x30, .what = "the ground" },
    };
    for (checks) |c| {
        if (c.x >= img.w or c.y >= img.h or !eqRgb(pixelAt(img, c.x, c.y), c.r, c.g, c.b)) {
            const p = if (c.x < img.w and c.y < img.h) pixelAt(img, c.x, c.y) else [3]u8{ 0, 0, 0 };
            std.debug.print("[FAIL] {s}: {s} at ({d},{d}) was {any}, wanted ({d},{d},{d})\n", .{ spec.name, c.what, c.x, c.y, p, c.r, c.g, c.b });
            reportFailure(spec.name, "the compositor did not paint a region correctly", log_path);
            return false;
        }
    }
    return true;
}

/// The focus drill's host side: once the client's two windows are up,
/// type `a`, Tab, Alt-Tab, `b` on the keyboard. Plain Tab stays in the
/// focused (second) window, Alt-Tab moves focus to the first, and `b` goes
/// there — the client checks the routing and logs the verdict, which the
/// runner waits on (`focus: ok`).
fn focusDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "focus: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the focus client never came up", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!q.sendKey("a") or !q.sendKey("tab") or !q.chord("alt", "tab") or !q.sendKey("b")) {
        reportFailure(spec.name, "QMP could not type the focus sequence", log_path);
        return false;
    }
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "focus: ok") != null) break;
        if (std.mem.indexOf(u8, content, "focus: bad") != null) {
            reportFailure(spec.name, "the compositor routed keys to the wrong window", log_path);
            return false;
        }
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the focus routing was never confirmed", log_path);
            return false;
        }
    }
    // "focus: ok" is the proof: keys reached the focused window and Alt-Tab
    // moved focus, both routed by the compositor. There is no on-screen
    // cue to sample here — focuscli draws plain solid windows with no
    // titlebar; the *visible* focus cue is a window dimming its own chrome
    // (a titlebar's traffic lights + title), exercised by the guishell /
    // desktop drills whose windows have chrome.
    return true;
}

/// The trusted-path drill (`trust`): a login greeter claims the trusted
/// path — its surface takes focus, the compositor lights the secure strip
/// along the top of the scanout, and the keystroke the host types reaches
/// the greeter alone. A hostile client is refused the trusted path and
/// never sees the keystroke. We wait for both to be up, type a key, and
/// check the verdict logs plus the secure strip in a screendump.
fn trustDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    // The greeter attached: its login surface is focused and the secure
    // strip is lit. (We do not wait for the hostile client here — the
    // compositor is single-threaded, so once the greeter blocks reading
    // the keyboard the hostile client's requests queue behind it; type
    // the key first, then confirm the refusals.)
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "trust: FAKE ATTACHED") != null) {
            reportFailure(spec.name, "a client with no token was granted the trusted path", log_path);
            return false;
        }
        if (std.mem.indexOf(u8, content, "trust: attached") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the login greeter never came up", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // Type the "passphrase" key. It must reach the login greeter and no one else.
    if (!q.sendKey("p")) {
        reportFailure(spec.name, "QMP could not type the passphrase key", log_path);
        return false;
    }
    // The greeter received it (trust: ok), the hostile client was refused
    // the trusted path (trust: fake refused), and nothing ever leaked.
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "trust: LEAK") != null) {
            reportFailure(spec.name, "the passphrase leaked to the hostile client", log_path);
            return false;
        }
        if (std.mem.indexOf(u8, content, "trust: FAKE ATTACHED") != null) {
            reportFailure(spec.name, "a client with no token was granted the trusted path", log_path);
            return false;
        }
        const done = std.mem.indexOf(u8, content, "trust: ok") != null and
            std.mem.indexOf(u8, content, "trust: fake refused") != null;
        if (done) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the trusted-path verdict was never confirmed", log_path);
            return false;
        }
    }
    // The unspoofable indicator: the strip along the very top of the
    // scanout is the secure colour (RGB 0,102,204) while the login surface
    // is focused, and the ground below it is not — a client cannot forge it.
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    if (!q.screendump(ppm_path)) {
        reportFailure(spec.name, "QMP screendump failed", log_path);
        return false;
    }
    const img = readPpm(ppm_path) orelse {
        reportFailure(spec.name, "the screendump was not a readable image", log_path);
        return false;
    };
    if (!eqRgb(pixelAt(img, 320, 4), 0x00, 0x66, 0xCC)) {
        std.debug.print("[FAIL] {s}: secure strip not lit at (320,4): {any}\n", .{ spec.name, pixelAt(img, 320, 4) });
        reportFailure(spec.name, "the trusted-path indicator is not showing for the login surface", log_path);
        return false;
    }
    if (eqRgb(pixelAt(img, 320, 40), 0x00, 0x66, 0xCC)) {
        reportFailure(spec.name, "the secure colour bled below the reserved top strip", log_path);
        return false;
    }
    return true;
}

/// One semantic input at a time: QMP acceptance is not guest consumption.
/// The gallery opts into render sequence acknowledgements, so TCG cannot
/// accumulate modifier/key frames faster than the bounded virtqueue drains.
const GuiInput = struct {
    q: *Qmp,
    spec: Spec,
    log_path: []const u8,
    polls: *u64,
    serial: usize = 0,

    fn settled(self: *GuiInput) !bool {
        const needle = try std.fmt.allocPrint(gpa, "gui: input settled {d}.", .{self.serial});
        return waitLogN(self.log_path, needle, 1, "the gui input was not consumed and rendered", self.spec, self.polls);
    }
    fn ack(self: *GuiInput) !bool {
        self.serial += 1;
        return self.settled();
    }
    fn key(self: *GuiInput, code: []const u8) !bool {
        return self.q.sendKey(code) and try self.ack();
    }
    fn chord(self: *GuiInput, modifier: []const u8, code: []const u8) !bool {
        return self.q.chord(modifier, code) and try self.ack();
    }
};

/// The page-flip drill (`flipfake`): wait for the keep question and
/// the window; screendump the question; press Enter (the compositor's
/// alone while the question is up); then press the window's button
/// twelve times, each press acknowledged by its render. The model's
/// frame counter stops along the way and the compositor goes back; the
/// presses go on either way. The Spec's lines say the rest.
fn flipfakeDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "gui: ready", 1, "the window never rendered", spec, polls)) return false;
    if (!try waitLogN(log_path, "gpu: keep this display? asked on the screen", 1, "the keep question was never asked", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(500);
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}-keep.ppm", .{ check_dir, spec.name });
    _ = q.screendump(ppm_path);
    if (!keepBoxShown(spec, log_path, ppm_path)) return false;
    if (!q.sendKey("ret")) return sfail(spec, log_path, "press Enter at the keep question");
    if (!try waitLogN(log_path, "hvs: KEPT", 1, "the keep answer did not reach the driver", spec, polls)) return false;
    if (!try waitLogN(log_path, "hvs: trial summary (at keep): ", 1, "the driver gave no account of the try at keep", spec, polls)) return false;
    // The vertical blank by interrupt (the model's pixel valve, its line
    // signalled by the driver's stand-in for the kernel): tried before
    // the first list, the flips' clock after, the compositor told by the
    // driver's bell, and flips seen taken at an interrupt (the vblank
    // line said with the costs at keep).
    if (!try waitLogN(log_path, "by interrupt from here, a flip seen taken at the vertical blank after it", 1, "the vertical blank was not tried before the first list", spec, polls)) return false;
    if (!try waitLogN(log_path, "gpu: told by the display driver's bell at the vertical blank", 1, "the compositor did not take the driver's bell", spec, polls)) return false;
    if (!try waitLogN(log_path, "hvs: vblank: ", 1, "the driver said nothing of the vertical blanks", spec, polls)) return false;
    {
        const log = readLog(log_path);
        if (std.mem.indexOf(u8, log, "hvs: vblank: NOT TRIED") != null) return sfail(spec, log_path, "the vertical blank was refused on the model");
        var seen: u32 = 0;
        var rest = log;
        while (std.mem.indexOf(u8, rest, "flips seen at irq ")) |at| {
            seen += parseAfter(rest[at..], "flips seen at irq ") orelse 0;
            rest = rest[at + 1 ..];
        }
        if (seen == 0) return sfail(spec, log_path, "no flip was seen taken at a vertical blank");
    }
    // `flipfake` only: a second driver on the model, its pixel valve
    // withheld, says so in one line and tries nothing.
    if (std.mem.eql(u8, spec.name, "flipfake")) {
        if (!try waitLogN(log_path, "hvs: vblank: NOT GIVEN: no pixel valve and no interrupt", 1, "the driver given no pixel valve did not say so", spec, polls)) return false;
    }
    // The pointer: the compositor tries the controller's plane at its
    // first move (the flips running, the 32-bit step settled); once it
    // is on, moves go to the driver alone and the model's composed
    // pixels are held to the image, here at a corner where the plane is
    // clipped to 10x4 (1270 and 1020 survive the tablet's scaling).
    if (!moveScanout(&q, 640, 512)) return sfail(spec, log_path, "move the pointer");
    if (!try waitLogN(log_path, "gpu: the pointer is the controller's plane", 1, "the pointer never became the controller's plane", spec, polls)) return false;
    if (!try waitLogN(log_path, "hvs: the pointer's plane runs with no error bits", 1, "the driver never saw the pointer's plane run", spec, polls)) return false;
    var px: u32 = 640;
    for (0..20) |_| {
        px += 25;
        if (!moveScanout(&q, px, 512)) return sfail(spec, log_path, "move the pointer");
        sleepMs(20);
    }
    // The refusal probe (both drivers' arg bit 512, the hvsrefuse
    // trial's path): once the pointer's plane runs, it is pointed for
    // twelve frames at a buffer made before the confinement (never
    // granted) and put back. `flipbare`'s model has its IOMMU in the
    // path (refused at that buffer, the square the trap page's zeros);
    // `flipfake`'s beside it (nothing refused, the buffer's checkerboard
    // composed). The corner check below is the put-back's: the pointer
    // composed as drawn again.
    {
        const bare = std.mem.eql(u8, spec.name, "flipbare");
        if (!try waitLogN(log_path, "hvs: refusal probe: done, the pointer's plane back at its image", 1, "the refusal probe did not end clean", spec, polls)) return false;
        const log = readLog(log_path);
        const verdict = if (bare) "hvs: refusal probe: PROVEN: iommu@5200 refused the HVS's reads of the ungranted buffer 2d000000+16384: " else "hvs: refusal probe: NOT PROVEN: no refusal while the HVS was pointed at the ungranted buffer";
        if (std.mem.indexOf(u8, log, verdict) == null) return sfail(spec, log_path, if (bare) "the probe was not PROVEN with the model's IOMMU in the path" else "the probe was not NOT PROVEN with the model's IOMMU beside the path");
        const square = if (bare) "not the pattern: the trap page's zeros" else "the buffer's own pattern: the reads went past the IOMMU";
        if (std.mem.indexOf(u8, log, square) == null) return sfail(spec, log_path, "the model did not compose the probe's square as its IOMMU says");
        if (std.mem.indexOf(u8, log, "hvs: REFUSAL PROBE: the pointer's plane is pointed next") == null) return sfail(spec, log_path, "the probe's marked line was not said");
    }
    if (!moveScanout(&q, 1270, 1020)) return sfail(spec, log_path, "move the pointer to the corner");
    if (!try waitLogN(log_path, "hvs: (model) the pointer at 1270,1020 (as drawn, plane 10x4 at 1270,1020)", 1, "the model did not compose the pointer clipped at the corner", spec, polls)) return false;
    if (std.mem.indexOf(u8, readLog(log_path), "(WRONG,") != null) return sfail(spec, log_path, "the model composed the pointer's pixels wrong");
    if (!moveScanout(&q, 640, 512)) return sfail(spec, log_path, "move the pointer back");
    // A window dragged by its titlebar, a move every 15 ms: what each
    // present copied is the window's own damage (merged per buffer, not
    // a stack of nearly the same rectangle), and the pointer goes with
    // the flip that shows the window under it (`gpu: flips: a window
    // dragged:`, said when the drag ends, with how many flips carried it).
    // `flipbare` only: its model's frame counter never stops, where
    // `flipfake`'s stops after twelve flips to drill the revert.
    if (std.mem.eql(u8, spec.name, "flipbare")) {
        const dots = parseDot(readLog(log_path), "max=") orelse return sfail(spec, log_path, "find the window's titlebar (gui: dots)");
        const fx = dots[0] + 80;
        const fy = dots[1];
        const ax = struct {
            fn f(v: i64, span: u64) u32 {
                return @intCast(@as(u64, @intCast(v)) * 32768 / span);
            }
        }.f;
        if (!q.sendPointer(ax(fx, scanout_w), ax(fy, scanout_h))) return sfail(spec, log_path, "move to the titlebar");
        sleepMs(100);
        if (!q.sendClick(true)) return sfail(spec, log_path, "press the titlebar");
        const steps: i64 = 40;
        var i: i64 = 1;
        while (i <= steps) : (i += 1) {
            if (!q.sendPointer(ax(@as(i64, fx) + 6 * i, scanout_w), ax(@as(i64, fy) + 4 * i, scanout_h))) return sfail(spec, log_path, "drag the window");
            sleepMs(15);
        }
        sleepMs(200);
        if (!q.sendClick(false)) return sfail(spec, log_path, "let go of the titlebar");
        if (!try waitLogN(log_path, "gui: Flips moved to", 1, "dragging the titlebar did not move the window", spec, polls)) return false;
        if (!try waitLogN(log_path, "gpu: flips: a window dragged: ", 1, "the compositor gave no account of the drag", spec, polls)) return false;
        const log = readLog(log_path);
        const at = std.mem.lastIndexOf(u8, log, "gpu: flips: a window dragged: ").?;
        const carried = parseAfter(log[at..], "(the pointer carried by ") orelse 0;
        if (carried == 0) return sfail(spec, log_path, "no flip carried the pointer while the window was dragged");
        if (std.mem.indexOf(u8, log, "(WRONG,") != null) return sfail(spec, log_path, "the model composed the pointer's pixels wrong while dragging");
        if (!moveScanout(&q, 640, 512)) return sfail(spec, log_path, "move the pointer back");
    }
    var input = GuiInput{ .q = &q, .spec = spec, .log_path = log_path, .polls = polls };
    if (!try input.settled()) return false;
    for (0..11) |_| {
        sleepMs(300);
        if (!try input.key("ret")) return false;
    }
    sleepMs(300);
    if (!q.sendKey("ret")) return sfail(spec, log_path, "press the button the last time");
    return true;
}

/// The keep question on the screen, as the compositor said it drew it:
/// `flipfake` gives it the font service, so the question must be the
/// system's look (the toolkit's sheet in the dark theme the drill's
/// settings serve: its surface inside, its window outline at the top
/// edge, the primary fill of the Enter key, ink in the title and body
/// colours); `flipbare` gives none, so it must be the built-in box (its
/// ground, the trusted path's border). The box's place comes from the
/// compositor's line; the colours are checked against the palette here.
fn keepBoxShown(spec: Spec, log_path: []const u8, ppm_path: []const u8) bool {
    const styled = std.mem.eql(u8, spec.name, "flipfake");
    const content = readLog(log_path);
    const head = if (styled) "gpu: the keep question in the system's look: " else "gpu: the keep question in the built-in box (";
    const at = std.mem.indexOf(u8, content, head) orelse return sfail(spec, log_path, if (styled) "the keep question was not drawn in the system's look" else "the keep question was not the built-in box");
    const line_end = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
    const line = content[at..line_end];
    const box_at = std.mem.indexOf(u8, line, "a box ") orelse return sfail(spec, log_path, "the keep question's line gives no box");
    var it = std.mem.tokenizeAny(u8, line[box_at + "a box ".len ..], "x ,");
    var v: [4]usize = undefined;
    for (&v, 0..) |*d, i| {
        if (i == 2) _ = it.next(); // "at"
        d.* = std.fmt.parseInt(usize, it.next() orelse "", 10) catch return sfail(spec, log_path, "the keep question's box did not parse");
    }
    const bw = v[0];
    const bh = v[1];
    const bx = v[2];
    const by = v[3];
    const img = readPpm(ppm_path) orelse return sfail(spec, log_path, "read the keep question's screendump");
    if (bx + bw > img.w or by + bh > img.h or bw < 40 or bh < 40) return sfail(spec, log_path, "the keep question's box is off the screen");
    const Rgb = struct {
        fn of(c: u32) [3]u8 {
            return .{ @truncate(c >> 16), @truncate(c >> 8), @truncate(c) };
        }
        fn count(im: Ppm, x0: usize, y0: usize, w: usize, h: usize, c: u32) usize {
            var n: usize = 0;
            for (y0..y0 + h) |y| for (x0..x0 + w) |x| {
                if (std.mem.eql(u8, &pixelAt(im, x, y), &of(c))) n += 1;
            };
            return n;
        }
    };
    const inside = pixelAt(img, bx + bw / 2, by + 6);
    const edge = pixelAt(img, bx + bw / 2, by);
    if (styled) {
        // ui.palette's dark theme, normal contrast, default colours.
        const surface: u32 = 0x22252a;
        const window_border: u32 = 0x565c66;
        const primary: u32 = 0x3d7dff;
        const title: u32 = 0xf0f3fa;
        const text: u32 = 0xe6e9f0;
        if (!std.mem.eql(u8, &inside, &Rgb.of(surface))) {
            std.debug.print("[FAIL] {s}: the sheet is {any}, wanted the theme's surface\n", .{ spec.name, inside });
            return sfail(spec, log_path, "the keep question's sheet is not the theme's surface");
        }
        if (!std.mem.eql(u8, &edge, &Rgb.of(window_border))) return sfail(spec, log_path, "the keep question's sheet has not the theme's outline");
        if (Rgb.count(img, bx, by, bw, bh, primary) < 100) return sfail(spec, log_path, "the keep question's Enter key is not in the primary fill");
        if (Rgb.count(img, bx, by, bw, bh, title) == 0 or Rgb.count(img, bx, by, bw, bh, text) == 0) return sfail(spec, log_path, "the keep question has no ink in the theme's title and text colours");
    } else {
        if (!std.mem.eql(u8, &inside, &Rgb.of(0x101820))) return sfail(spec, log_path, "the built-in box's ground is not shown");
        if (!std.mem.eql(u8, &edge, &Rgb.of(0x0066cc))) return sfail(spec, log_path, "the built-in box has not the trusted path's border");
    }
    return true;
}

/// The mshl GUI drill (`gui`): mshrun runs a GUI defined in mshl as a
/// pure view/update service. Exercise increment, field editing, clipboard,
/// password protection, undo/redo, switches and dialog confirmation, then
/// quit and assert the exact final state. Each semantic input waits for
/// the guest's completed render; the final quit is acknowledged by exit.
fn guiDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the gui app never rendered", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    var input = GuiInput{ .q = &q, .spec = spec, .log_path = log_path, .polls = polls };
    if (!try input.settled()) return false;
    // Enter fires "increment" (count -> 1). Capture the completed render.
    if (!try input.key("ret")) return false;
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    _ = q.screendump(ppm_path);
    // Traverse past the disabled action into the field and edit it.
    // A disabled button must never take focus.
    for ([_][]const u8{ "tab", "tab", "x" }) |k| {
        if (!try input.key(k)) return false;
    }
    // Cross-field clipboard transfer, cut/undo and redo, plus focus reveal
    // into the nested scroll viewport. Control-A keeps Emacs semantics;
    // the Command modifier selects all and owns the familiar shortcuts.
    for ([_][]const u8{ "a", "c", "x", "z" }) |key| {
        if (!try input.chord("meta_l", key)) return false;
    }
    if (!try input.key("tab")) return false;
    if (!try input.chord("meta_l", "v")) return false;
    if (!try input.chord("meta_l", "z")) return false;
    if (!q.chord2("shift", "meta_l", "z") or !try input.ack()) return false;
    _ = q.screendump(check_dir ++ "/gui-edit-scroll.ppm");
    // A password selection must neither replace the clipboard nor be cut.
    if (!try input.key("tab")) return false;
    for ([_][]const u8{ "a", "c", "x" }) |key| {
        if (!try input.chord("meta_l", key)) return false;
    }
    if (!try input.chord("shift", "tab")) return false;
    if (!try input.chord("meta_l", "a") or !try input.chord("meta_l", "v")) return false;
    // The switches: Tab past the password to "dark" and flip it with
    // Space, "notify" with Enter, the "agree" checkbox with Space; the
    // disabled "managed" switch is never reached. Then the dialog: Enter on
    // "Delete all…" opens it with the focus on Keep; Escape fires Keep and
    // closes it, handing the focus back to the button; Enter reopens it,
    // Tab reaches Delete, Enter confirms. The focus returns to the button
    // again, so two Tabs reach "quit" by wrapping through "inc".
    for ([_][]const u8{ "tab", "tab", "spc", "tab", "ret", "tab", "spc", "tab", "ret", "esc", "ret" }) |k| {
        if (!try input.key(k)) return false;
    }
    _ = q.screendump(check_dir ++ "/gui-dialog.ppm");
    for ([_][]const u8{ "tab", "ret" }) |k| {
        if (!try input.key(k)) return false;
    }
    _ = q.screendump(check_dir ++ "/gui-switches.ppm");
    for ([_][]const u8{ "tab", "tab" }) |k| {
        if (!try input.key(k)) return false;
    }
    // Quit has no next render; the exact final-state assertion acknowledges it.
    if (!q.sendKey("ret")) return false;
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: done count=1 name=Mossx other=Mossx secret_len=7 dark=true notify=true agree=true wiped=true") != null) {
            if (std.mem.count(u8, content, "gui: dialog confirm open") != 2 or std.mem.count(u8, content, "gui: dialog closed") != 2) {
                reportFailure(spec.name, "the dialog did not open and close twice (Escape, then Delete)", log_path);
                return false;
            }
            break;
        }
        if (std.mem.indexOf(u8, content, "gui: done count=") != null) {
            reportFailure(spec.name, "the gui app closed with the wrong final editing state", log_path);
            return false;
        }
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the gui app never updated its state and closed", log_path);
            return false;
        }
    }
    return true;
}

/// The mshl GUI login drill (`guilogin`): mshrun runs a login form
/// written in mshl with text-input fields. We type a username, Tab, a
/// password, screendump the filled form, then Tab to the button and
/// Enter to submit. The runtime hands the typed text to `update` in the
/// event's fields; the app checks the credentials and logs the result.
fn guiLoginDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the login form never rendered", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // Edit "axice" into "alice": Emacs home/forward, Shift selection,
    // replace, kill/yank; then reverse traversal must return to this field.
    if (!q.typeText("axice") or !q.chord("ctrl", "a") or !q.chord("ctrl", "f") or
        !q.chord("shift", "right") or !q.typeText("l") or !q.chord("ctrl", "k") or
        !q.chord("ctrl", "y") or !q.sendKey("tab") or !q.chord("shift", "tab"))
        return sfail(spec, log_path, "edit username");
    sleepMs(100);
    _ = q.sendKey("tab");
    sleepMs(100);
    if (!q.typeText("secret")) {
        reportFailure(spec.name, "QMP could not type the password", log_path);
        return false;
    }
    sleepMs(250);
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    _ = q.screendump(ppm_path);
    // Tab to the button, Enter to submit.
    _ = q.sendKey("tab");
    sleepMs(100);
    _ = q.sendKey("ret");
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: login who=alice") != null) break;
        if (std.mem.indexOf(u8, content, "login failed") != null) {
            reportFailure(spec.name, "the typed credentials did not reach update intact", log_path);
            return false;
        }
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the login was never accepted", log_path);
            return false;
        }
    }
    return true;
}

/// The mshl trusted-login drill (`gtrust`): the same login form, but on
/// the trusted path. Once it renders we screendump and check the
/// compositor's secure strip is lit at the top of the scanout — the
/// unspoofable proof this is the real login surface — then sign in as in
/// the plain login drill and confirm the app accepted the credentials.
fn gtrustDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the trusted login never rendered", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // The secure strip: a band across the very top of the scanout, the
    // compositor's own, lit only while the login surface has focus.
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    if (!q.screendump(ppm_path)) {
        reportFailure(spec.name, "QMP screendump failed", log_path);
        return false;
    }
    if (readPpm(ppm_path)) |img| {
        if (!eqRgb(pixelAt(img, 320, 4), 0x00, 0x66, 0xCC)) {
            std.debug.print("[FAIL] {s}: secure strip not lit at (320,4): {any}\n", .{ spec.name, pixelAt(img, 320, 4) });
            reportFailure(spec.name, "the login is not on the trusted path (no secure strip)", log_path);
            return false;
        }
    } else {
        reportFailure(spec.name, "the trusted-login screendump was not readable, so the secure strip was not checked", log_path);
        return false;
    }
    // Sign in.
    if (!q.typeText("alice")) {
        reportFailure(spec.name, "QMP could not type the username", log_path);
        return false;
    }
    sleepMs(100);
    _ = q.sendKey("tab");
    sleepMs(100);
    if (!q.typeText("secret")) {
        reportFailure(spec.name, "QMP could not type the password", log_path);
        return false;
    }
    sleepMs(100);
    _ = q.sendKey("tab");
    sleepMs(100);
    _ = q.sendKey("ret");
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: tlogin who=alice") != null) break;
        if (std.mem.indexOf(u8, content, "wrong credentials") != null) {
            reportFailure(spec.name, "the typed credentials did not reach update intact", log_path);
            return false;
        }
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the trusted login was never accepted", log_path);
            return false;
        }
    }
    return true;
}

/// The GUI front-door drill (`gsession`): the trusted login form again,
/// but the credentials are real — `login` authenticates against the
/// session manager, which opens a session on the user's home. We wait
/// for the form, sign in as the real user (alice / alice-pass), and
/// confirm the manager opened a session and the greeter reported it.
fn gsessionDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the login form never rendered", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // The system types German here (conf/keyboard-signin.msh): the
    // secure strip says so, and the login surface has no Compose key
    // (Caps Lock is the system's Compose key; on the login it locks).
    if (!try waitLogN(log_path, "comp: secure strip shows DE", 1, "the secure strip did not show the system's German layout", spec, polls)) return false;
    if (!try waitLogN(log_path, "keysvc: a trusted surface has the keys: no Compose key", 1, "keysvc was not told the login has the keys", spec, polls)) return false;
    if (!q.typeText("alice")) {
        reportFailure(spec.name, "QMP could not type the username", log_path);
        return false;
    }
    // Caps Lock, o, e: with Compose it would be œ (and two Backspaces
    // would take the name's e too); on the login it is "OE", taken back.
    for ([_][]const u8{ "caps_lock", "o", "e", "backspace", "backspace", "caps_lock" }) |k| {
        if (!q.sendKey(k)) return sfail(spec, log_path, "type Caps Lock, o, e and take them back");
        sleepMs(60);
    }
    sleepMs(100);
    _ = q.sendKey("tab");
    sleepMs(100);
    // alice-pass on German: its hyphen is the key at US slash.
    for ([_][]const u8{ "a", "l", "i", "c", "e", "slash", "p", "a", "s", "s" }) |k| {
        if (!q.sendKey(k)) {
            reportFailure(spec.name, "QMP could not type the passphrase", log_path);
            return false;
        }
        sleepMs(40);
    }
    sleepMs(100);
    _ = q.sendKey("tab");
    sleepMs(100);
    _ = q.sendKey("ret");
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        // Both signals: the manager opened a real session for alice, and
        // the greeter got the answer back.
        const ok = std.mem.indexOf(u8, content, "usersvc: session opened for alice") != null and
            std.mem.indexOf(u8, content, "gui: session ok who=alice") != null;
        if (ok) break;
        if (std.mem.indexOf(u8, content, "gui: sign-in refused") != null) {
            reportFailure(spec.name, "the GUI credentials did not authenticate a real session", log_path);
            return false;
        }
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "no session was ever opened from the GUI login", log_path);
            return false;
        }
    }
    return true;
}

/// The first-boot drill (`firstboot`): a volume nobody has an account
/// on. The setup program's form is first: we make "ada" there, with her
/// passphrase typed twice. The program ends, the login form that waits
/// on it comes up, and ada signs in with what she just chose: the
/// record the setup wrote is one a login unseals.
fn firstbootDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "gui: ready", 1, "the setup form never rendered", spec, polls)) return false;
    // The network step is asked only on a machine with a Wi-Fi card that
    // came up, which QEMU has not: its form (and its "Looking for
    // networks…" and "Joining…") is not reachable here, only on a board.
    // The step is passed by, and says so.
    if (countOccurrences(readLog(log_path), "[first-boot-drill] first-boot: no Wi-Fi card to ask about") != 1) return sfail(spec, log_path, "pass the network step by on a machine with no Wi-Fi card");
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(200);
    _ = q.screendump(check_dir ++ "/firstboot-form.ppm");
    for ([_][]const u8{ "ada", "ada-pass", "ada-pass" }) |text| {
        if (!q.typeText(text)) return sfail(spec, log_path, "type into the setup form");
        sleepMs(100);
        _ = q.sendKey("tab");
        sleepMs(100);
    }
    _ = q.sendKey("ret");
    // The account takes seconds to make, and the form says so while it
    // waits (its fields and button disabled) instead of sitting as it was.
    if (!try waitLogN(log_path, "[first-boot-drill] first-boot: the form says: Creating the account…", 1, "the setup form did not say it was making the account", spec, polls)) return false;
    if (!try waitLogN(log_path, "usersvc: the first user, an administrator: ada", 1, "the setup form made no user", spec, polls)) return false;
    if (!try waitLogN(log_path, "init: step done: first-boot-drill", 1, "the setup program did not end once the user was made", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: ready", 2, "the login form never followed the setup", spec, polls)) return false;
    // The login screen (scripts/screen-login.msh, the Pi's) and what a
    // person gets wrong at it. On the Pi, 2026-12-12, Enter in the name
    // field with the passphrase empty ended the screen for good. Each
    // mistake is said on the form, which stays up (no `gui: closed`
    // until a sign-in is sent), and nothing typed ends the script.
    const says = "gui: the form says: ";
    const wrong = says ++ "That name and passphrase did not work. Try again.";
    // Enter with nothing typed.
    if (!keys(&q, &.{"ret"})) return sfail(spec, log_path, "press Enter in the empty name field");
    if (!try waitLogN(log_path, says ++ "Type your name.", 1, "an empty name was not caught on the form", spec, polls)) return false;
    // A name, then Enter: that moves to the passphrase field (it is not
    // a sign-in), so a second Enter, in the empty passphrase field,
    // asks for the passphrase.
    if (!q.typeText("ada")) return sfail(spec, log_path, "type the name");
    if (!keys(&q, &.{"ret"}) or !keys(&q, &.{"ret"})) return sfail(spec, log_path, "press Enter twice");
    if (!try waitLogN(log_path, says ++ "Type your passphrase.", 1, "Enter in the name field did not go on to an empty passphrase, or that was not caught", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "gui: closed") != 1) return sfail(spec, log_path, "keep the form up through empty fields (only the setup's window has closed)");
    // A wrong passphrase. The form stays up while it is checked, saying
    // "Checking…" with its fields and button disabled; the refusal is
    // said in the same window, with the name kept and the keyboard in an
    // emptied passphrase field. Until 2026-12-13 the window closed on
    // Enter and a new one opened after the two-second check (the Pi's
    // log: `gui: closed`, the refusal, `gui: placed`).
    const tag = "[first-login-dril] "; // the unit's name, as the log cuts it
    const checking = tag ++ says ++ "Checking…";
    const submitted = tag ++ "gui: action login";
    const placed = tag ++ "gui: placed";
    const placed_before = countOccurrences(readLog(log_path), placed);
    const submits_before = countOccurrences(readLog(log_path), submitted);
    if (!q.typeText("not-her-pass") or !keys(&q, &.{"ret"})) return sfail(spec, log_path, "type a wrong passphrase");
    if (!try waitLogN(log_path, checking, 1, "the form did not say it was checking", spec, polls)) return false;
    // Keys typed while it checks are dropped when the check is over,
    // not typed into the next attempt's passphrase field: three now.
    // (The check is two seconds of the session manager's pause.)
    if (!q.typeText("zzz")) return sfail(spec, log_path, "type during the check");
    // `gui: action login` is said once the frame its update made (the
    // checking state) has been committed: the picture is that state.
    if (!try waitLogN(log_path, submitted, submits_before + 1, "the checking state was never drawn", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), tag ++ "gui: sign-in refused") == 0) {
        _ = q.screendump(check_dir ++ "/firstboot-checking.ppm");
    }
    if (!try waitLogN(log_path, "gui: sign-in refused (denied); asking again", 1, "a wrong passphrase was not refused and asked again", spec, polls)) return false;
    if (!try waitLogN(log_path, wrong, 1, "the form did not say the passphrase was not right", spec, polls)) return false;
    if (!try waitLogN(log_path, tag ++ "gui: busy over; dropped 3 keys", 1, "the keys typed during the check were not dropped (three, said once the check was over)", spec, polls)) return false;
    {
        const content = readLog(log_path);
        if (countOccurrences(content, "gui: closed") != 1 or countOccurrences(content, placed) != placed_before or countOccurrences(content, tag ++ "gui: ready") != 1) {
            return sfail(spec, log_path, "keep the same window up through the check and the refusal (no close, no new window)");
        }
    }
    _ = q.screendump(check_dir ++ "/firstboot-refused.ppm");
    // ...so the passphrase alone, typed now, signs her in: the name was
    // kept, the field emptied, and the dropped keys are not in it.
    if (!q.typeText("ada-pass") or !keys(&q, &.{"ret"})) return sfail(spec, log_path, "type the passphrase after the refusal");
    if (!try waitLogN(log_path, checking, 2, "the form did not say it was checking the second time", spec, polls)) return false;
    if (!try waitLogN(log_path, "usersvc: session opened for ada", 1, "the user the setup made could not sign in (the name was not kept, the passphrase field not emptied, or keys typed during the check were in it)", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: session ok who=ada", 1, "the login screen did not see the session end", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "gui: closed") != 2) return sfail(spec, log_path, "close the form once, when she signed in");
    // The screen ends with the session (`once`): init starts it again,
    // as it does the Pi's, and it comes back.
    if (!try waitLogN(log_path, "init: unit died; restarted it (one-for-one): first-login-drill", 1, "init did not start the login screen again when it ended", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: ready", 3, "the login screen did not come back", spec, polls)) return false;
    // A name longer than any account's (17 bytes and more): `login`'s
    // length rule, which stopped the Pi's screen, is a refusal like a
    // wrong passphrase, and says the same, in the same window.
    if (!q.typeText("adaaaaaaaaaaaaaaaaaaaa") or !keys(&q, &.{"tab"}) or !q.typeText("ada-pass") or !keys(&q, &.{"ret"})) return sfail(spec, log_path, "type a name too long");
    if (!try waitLogN(log_path, "gui: sign-in refused (denied); asking again", 2, "a name too long was not refused and asked again", spec, polls)) return false;
    if (!try waitLogN(log_path, wrong, 2, "the form did not say a name too long was not right", spec, polls)) return false;
    // A name with no account: the same sentence, never which was wrong.
    if (!keys(&q, &.{"shift-tab"}) or !q.chord("ctrl", "u") or !q.typeText("nobody") or !keys(&q, &.{"tab"}) or !q.typeText("ada-pass") or !keys(&q, &.{"ret"})) return sfail(spec, log_path, "type a name with no account");
    if (!try waitLogN(log_path, "gui: sign-in refused (denied); asking again", 3, "a name with no account was not refused and asked again", spec, polls)) return false;
    if (!try waitLogN(log_path, wrong, 3, "the form did not say a name with no account was not right", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "gui: ready") != 3) return sfail(spec, log_path, "say both refusals in the window that was up");
    if (!keys(&q, &.{"shift-tab"}) or !q.chord("ctrl", "u") or !q.typeText("ada") or !keys(&q, &.{"tab"}) or !q.typeText("ada-pass") or !keys(&q, &.{"ret"})) return sfail(spec, log_path, "sign in on the screen that came back");
    if (!try waitLogN(log_path, "usersvc: session opened for ada", 2, "ada could not sign in on the screen that came back", spec, polls)) return false;
    // That end spends the budget (`restart: { max: 1 }`): init leaves
    // the screen down and starts the page that says so in its place.
    if (!try waitLogN(log_path, "init: starting in its place, as its unit file says: first-login-down", 1, "init did not start the down page in the login screen's place", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: ready", 4, "the down page never rendered", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/firstboot-down.ppm");
    // Closing it ends the drill (`once`; essential).
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close the down page");
    return true;
}

/// Keys pressed one after another, a beat apart, as a hand would.
fn keys(q: *Qmp, names: []const []const u8) bool {
    for (names) |k| {
        const ok = if (std.mem.eql(u8, k, "shift-tab")) q.chord("shift", "tab") else q.sendKey(k);
        if (!ok) return false;
        sleepMs(100);
    }
    return true;
}

/// The passphrase form's drill (`passform`). Boot 1, a blank
/// partition: the form asks for a new passphrase and for it again.
/// Boot 2, the volume that made: a wrong passphrase is refused at the
/// form, which asks again, and the right one opens it. Each time the
/// form says which question is up before anything is typed.
fn passformDrive(spec: Spec, log_path: []const u8, polls: *u64, run_no: u32) !bool {
    if (!try waitLogN(log_path, "passform: asking 1", 1, "the passphrase form never asked", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(200);
    _ = q.screendump(if (run_no == 1) check_dir ++ "/passform-new.ppm" else check_dir ++ "/passform-open.ppm");
    const first = if (run_no == 1) "form-pass" else "not-it";
    if (!q.typeText(first) or !q.sendKey("ret")) return sfail(spec, log_path, "type into the passphrase form");
    if (!try waitLogN(log_path, "passform: asking 2", 1, "the passphrase form did not ask a second time", spec, polls)) return false;
    sleepMs(200);
    if (run_no == 2) _ = q.screendump(check_dir ++ "/passform-refused.ppm");
    if (!q.typeText("form-pass") or !q.sendKey("ret")) return sfail(spec, log_path, "type into the passphrase form again");
    return true;
}

/// Non-overlapping occurrences of `needle` in `haystack`.
fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}

/// Poll the log until `needle` has appeared at least `n_needed` times (a
/// KERNEL PANIC or the timeout fails the drill with `why`).
fn waitLogN(log_path: []const u8, needle: []const u8, n_needed: usize, why: []const u8, spec: Spec, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (countOccurrences(content, needle) >= n_needed) return true;
        if ((spec.panic_is_failure and std.mem.indexOf(u8, content, "KERNEL PANIC") != null) or overdue(spec, n)) {
            reportFailure(spec.name, why, log_path);
            return false;
        }
    }
}

/// Parse `topbar: menu system cx=X cy=Y` — the system-menu title's hit-box
/// centre, which the bar logs so a drill can click it at any font scale.
/// Log out through the top bar's system menu: click "moss" (its logged
/// hit-box), wait for the dropdown, click the last item ("Log Out"). The bar
/// is the session's essential unit, so this ends the whole session.
fn desktopLogout(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    const popups = countOccurrences(readLog(log_path), "topbar: popup at");
    const menu = topbarMenu(readLog(log_path), "system") orelse {
        reportFailure(spec.name, "could not find the top bar's system menu", log_path);
        return false;
    };
    if (!clickScanout(q, menu[0], menu[1])) {
        reportFailure(spec.name, "QMP could not click the system menu", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "topbar: popup at", popups + 1, "the system menu did not open a dropdown", spec, polls)) return false;
    sleepMs(300);
    return systemMenuChoose(spec, log_path, polls, q, "Log Out", "topbar: exit note=logging out", "Log Out did not end the session");
}

/// The system menu is open: click `label` and wait for `marker`.
fn systemMenuChoose(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, label: []const u8, marker: []const u8, why: []const u8) !bool {
    const item = popupItem(readLog(log_path), label) orelse {
        reportFailure(spec.name, "could not find the system menu item", log_path);
        return false;
    };
    if (!clickScanout(q, item[0], item[1])) {
        reportFailure(spec.name, "QMP could not click the system menu item", log_path);
        return false;
    }
    return waitLogN(log_path, marker, 1, why, spec, polls);
}

/// The power drill (`power`): the same desktop as guishell, but the system
/// menu's Shut Down ends the machine: the bar asks its session init, the
/// session manager hands the request to the system init, and root's exit
/// code tells the kernel to power off — the drill's clean end.
fn powerDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    return powerMenuDrive(spec, log_path, polls, "Shut Down", "init: power request: off", "Shut Down did not reach the system init");
}
/// The restart drill (`restart`): Restart instead; root exits with the
/// restart code and the kernel resets, which -no-reboot turns into an exit.
///
/// Then the same disk boots again, and the log keeper's copy of the
/// first boot is what this one reads: alice opens Logs, picks the
/// earlier boot, finds in it the line the first boot's Restart wrote
/// (`init: power request: restart`, the last thing init logged before
/// it asked the keeper to write and the filesystem to commit), saves
/// that boot's lines through the Save dialog, and restarts again.
fn restartDrive(spec: Spec, log_path: []const u8, polls: *u64, run_no: u32) !bool {
    if (run_no == 1) {
        if (!try powerMenuDrive(spec, log_path, polls, "Restart", "init: power request: restart", "Restart did not reach the system init")) return false;
        // The keeper caught the boot from the ring's first line.
        if (!try waitLogN(log_path, "logkeep: keeping this boot's log as boot 1", 1, "the log keeper did not keep the first boot", spec, polls)) return false;
        if (countOccurrences(readLog(log_path), "before they could be kept") != 0) return sfail(spec, log_path, "keep the first boot's log from its first line");
        return true;
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // The same machine after a warm reset: the kernel found the first
    // boot's ring, and the keeper added to boot 1 only the lines it had
    // not kept (those after its last write: init's last words, the
    // kernel's reset line), as a clean stop, unmarked.
    if (!try waitLogN(log_path, "previous ring: found ", 1, "the kernel did not find the first boot's ring after the reset", spec, polls)) return false;
    // Waited for: the line's start had been seen and its end not yet
    // written, once (x86_64 in a gate on a loaded host, 2026-12-15).
    if (!try waitLogN(log_path, "stopped cleanly", 1, "see the first boot's ring say it stopped cleanly", spec, polls)) return false;
    if (!try waitLogN(log_path, "logkeep: previous ring: ", 1, "the log keeper did not read the first boot's ring", spec, polls)) return false;
    if (std.mem.indexOf(u8, readLog(log_path), "records added to boot 1 (") == null) return sfail(spec, log_path, "add the first boot's last lines to boot 1");
    if (!try waitLogN(log_path, "logkeep: keeping this boot's log as boot 2 in state/log (1 earlier kept", 1, "the log keeper did not begin the second boot after the first", spec, polls)) return false;
    if (!try desktopSignIn(spec, log_path, polls, &q, "alice", "alice-pass")) return false;
    if (!try waitLogN(log_path, "topbar: ready", 1, "the desktop top bar never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: ready", 1, "the desktop dock never came up", spec, polls)) return false;
    sleepMs(500);
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher for Logs");
    if (!try waitLogN(log_path, launcher_ready_line, 1, "the launcher did not open for Logs", spec, polls)) return false;
    if (!q.typeText("logs") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Logs");
    if (!try waitLogN(log_path, "console: up total=", 1, "Logs never read this boot's log", spec, polls)) return false;
    if (!try waitLogN(log_path, "console: kept boots=2", 1, "Logs did not list the first boot beside this one", spec, polls)) return false;
    // The boot picker: "This boot", then boot 1.
    var boots: ?[4]u32 = null;
    var waited: u32 = 0;
    while (waited < 30_000) : (waited += poll_ms) {
        if (listCount(readLog(log_path), "boots") == 2) {
            boots = parseListGeom(readLog(log_path), "boots");
            break;
        }
        sleepMs(poll_ms);
        polls.* += 1;
    }
    const bg = boots orelse return sfail(spec, log_path, "see the boot picker with two boots");
    sleepMs(300);
    if (!clickScanout(&q, bg[0], bg[1] + bg[2] + bg[2] / 2)) return sfail(spec, log_path, "pick the first boot");
    if (!try waitLogN(log_path, "console: boot 1 total=", 1, "picking the first boot did not read its kept log", spec, polls)) return false;
    const total = parseAfter(readLog(log_path), "console: boot 1 total=") orelse 0;
    if (total < 100) return sfail(spec, log_path, "read back the first boot's whole log (too few lines)");
    _ = q.screendump(check_dir ++ "/logs-boot1.ppm");
    // Its last words: the Restart that ended it.
    const field = widgetCenter(readLog(log_path), "filter-0") orelse return sfail(spec, log_path, "find the filter field");
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the filter field");
    sleepMs(200);
    if (!q.typeText("power request: restart")) return sfail(spec, log_path, "type the filter");
    const apply = widgetCenter(readLog(log_path), "apply") orelse return sfail(spec, log_path, "find the Filter button");
    if (!clickScanout(&q, apply[0], apply[1])) return sfail(spec, log_path, "click Filter");
    if (!try waitLogN(log_path, "console: filter 'power request: restart' matched=", 1, "the filter was not applied to the first boot", spec, polls)) return false;
    // Twice (the session's init and the machine's), and not more: the
    // lines recovered from the ring were not ones already kept.
    if ((parseAfter(readLog(log_path), "console: filter 'power request: restart' matched=") orelse 0) != 2) return sfail(spec, log_path, "find the first boot's Restart in its kept log, once from each init");
    // And the kernel's last line before the reset, which only the ring
    // could have kept: the keeper was gone by then.
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the filter field again");
    sleepMs(200);
    if (!q.chord("meta_l", "a") or !q.typeText("restart requested; resetting")) return sfail(spec, log_path, "type the second filter");
    if (!clickScanout(&q, apply[0], apply[1])) return sfail(spec, log_path, "click Filter again");
    if (!try waitLogN(log_path, "console: filter 'restart requested; resetting' matched=", 1, "the second filter was not applied", spec, polls)) return false;
    if ((parseAfter(readLog(log_path), "console: filter 'restart requested; resetting' matched=") orelse 0) != 1) return sfail(spec, log_path, "find the kernel's reset line, recovered from the ring, once");
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the filter field a third time");
    sleepMs(200);
    if (!q.chord("meta_l", "a") or !q.typeText("power request: restart")) return sfail(spec, log_path, "type the filter back");
    if (!clickScanout(&q, apply[0], apply[1])) return sfail(spec, log_path, "click Filter a third time");
    if (!try waitLogN(log_path, "console: filter 'power request: restart' matched=", 2, "the filter was not applied again", spec, polls)) return false;
    sleepMs(600);
    _ = q.screendump(check_dir ++ "/logs-boot1-filtered.ppm");
    // Save it where alice chooses.
    const save = widgetCenter(readLog(log_path), "save") orelse return sfail(spec, log_path, "find Save");
    // Both saves are staged (the broker's `begin_as`): the parts go to a
    // staging file the last renames over the name, so a save stopped
    // part-way leaves no truncated log under it.
    const staged = countOccurrences(readLog(log_path), "filepicker: staged save committed");
    if (!clickScanout(&q, save[0], save[1])) return sfail(spec, log_path, "click Save");
    if (!try waitLogN(log_path, "chooser: save dialog", 1, "the Save dialog did not open for the log", spec, polls)) return false;
    sleepMs(300);
    if (!q.chord("meta_l", "a") or !q.typeText("boot-1-log.txt") or !q.sendKey("ret")) return sfail(spec, log_path, "name the saved log");
    if (!try waitLogN(log_path, "console: saved boot-1-log.txt lines=", 1, "the first boot's line was not saved through the picker", spec, polls)) return false;
    if (!try waitLogN(log_path, "filepicker: staged save committed", staged + 1, "the log was not saved staged", spec, polls)) return false;
    sleepMs(800); // the Save dialog is closing; Logs must have the focus
    // And the whole boot, which is saved a part at a time (its first
    // part is 8 KB, so this boot's is more than one).
    const save_all = widgetCenter(readLog(log_path), "save-all") orelse return sfail(spec, log_path, "find Save boot");
    if (!clickScanout(&q, save_all[0], save_all[1])) return sfail(spec, log_path, "click Save boot");
    if (!try waitLogN(log_path, "chooser: save dialog", 2, "the Save dialog did not open for the whole boot", spec, polls)) return false;
    sleepMs(300);
    if (!q.chord("meta_l", "a") or !q.typeText("boot-1-all.txt") or !q.sendKey("ret")) return sfail(spec, log_path, "name the saved boot");
    if (!try waitLogN(log_path, "console: saved boot-1-all.txt lines=", 1, "the whole first boot was not saved", spec, polls)) return false;
    if ((parseAfter(readLog(log_path), "console: saved boot-1-all.txt lines=") orelse 0) < 100) return sfail(spec, log_path, "save every line of the first boot");
    if (!try waitLogN(log_path, "filepicker: staged save committed", staged + 2, "the whole boot was not saved staged", spec, polls)) return false;
    sleepMs(800);
    // Forget it: the sheet opens on Cancel, Tab reaches "Forget boot 1",
    // and the keeper, asked through its control endpoint, deletes it.
    const forget = widgetCenter(readLog(log_path), "forget") orelse return sfail(spec, log_path, "find Forget");
    if (!clickScanout(&q, forget[0], forget[1])) return sfail(spec, log_path, "click Forget");
    if (!try waitLogN(log_path, "gui: dialog forget-sheet open", 1, "the Forget sheet did not open", spec, polls)) return false;
    sleepMs(300);
    if (!q.sendKey("tab")) return false;
    sleepMs(100);
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "logkeep: forgot boot 1, as an administrator asked", 1, "the log keeper did not forget the first boot", spec, polls)) return false;
    if (!try waitLogN(log_path, "console: kept boots=1", 1, "Logs still listed the forgotten boot", spec, polls)) return false;
    sleepMs(500);
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Logs");
    if (!try waitLogN(log_path, "console: closed", 1, "Logs did not close", spec, polls)) return false;
    sleepMs(300);
    return systemMenuRestart(spec, log_path, polls, &q);
}
/// The kept-ring drill's host side: watch the first boot panic and
/// reset itself, the second take the first back from the ring and then
/// panic and halt (the loop guard: the first panicked early), and reset
/// the machine so the third can check the kept log.
fn keptringDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (std.mem.indexOf(u8, readLog(log_path), "keeps no ring") != null) return true;
    if (!try waitLogN(log_path, "keptring-test: a deliberate panic early in boot 1", 1, "the first boot did not panic", spec, polls)) return false;
    if (!try waitLogN(log_path, "!! resetting (panic=reset)", 1, "the first boot's panic did not reset the machine", spec, polls)) return false;
    if (!try waitLogN(log_path, "previous ring: that boot panicked", 1, "the second boot did not find the first's panic in the ring", spec, polls)) return false;
    if (std.mem.indexOf(u8, readLog(log_path), "panic=reset's loop guard") == null) return sfail(spec, log_path, "arm the loop guard after an early panic");
    if (!try waitLogN(log_path, "records added to a new boot 1 (", 1, "the log keeper did not make a boot of the first boot's ring", spec, polls)) return false;
    if (!try waitLogN(log_path, "keptring-test: a deliberate panic late in boot 2", 1, "the second boot did not panic", spec, polls)) return false;
    if (!try waitLogN(log_path, "!! core halted", 1, "the loop guard did not halt the second boot", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "!! resetting (panic=reset)") != 1) return sfail(spec, log_path, "halt rather than reset the second time");
    var q = qmpConnect(qmpPort()) catch return sfail(spec, log_path, "reach QEMU's QMP port");
    defer q.close();
    if (!q.execute("{\"execute\":\"system_reset\"}")) return sfail(spec, log_path, "reset the halted machine");
    return true;
}

fn systemMenuRestart(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    const popups = countOccurrences(readLog(log_path), "topbar: popup at");
    const menu = topbarMenu(readLog(log_path), "system") orelse return sfail(spec, log_path, "find the system menu");
    if (!clickScanout(q, menu[0], menu[1])) return sfail(spec, log_path, "click the system menu");
    if (!try waitLogN(log_path, "topbar: popup at", popups + 1, "the system menu did not open", spec, polls)) return false;
    sleepMs(300);
    return systemMenuChoose(spec, log_path, polls, q, "Restart", "init: power request: restart", "Restart did not reach the system init");
}
fn powerMenuDrive(spec: Spec, log_path: []const u8, polls: *u64, label: []const u8, marker: []const u8, why: []const u8) !bool {
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!try desktopSignIn(spec, log_path, polls, &q, "alice", "alice-pass")) return false;
    if (!try waitLogN(log_path, "topbar: ready", 1, "the desktop top bar never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: ready", 1, "the desktop dock never came up", spec, polls)) return false;
    sleepMs(500);
    const popups = countOccurrences(readLog(log_path), "topbar: popup at");
    const menu = topbarMenu(readLog(log_path), "system") orelse return sfail(spec, log_path, "find the system menu");
    if (!clickScanout(&q, menu[0], menu[1])) return sfail(spec, log_path, "click the system menu");
    if (!try waitLogN(log_path, "topbar: popup at", popups + 1, "the system menu did not open", spec, polls)) return false;
    sleepMs(300);
    _ = q.screendump(check_dir ++ "/power-menu.ppm");
    return systemMenuChoose(spec, log_path, polls, &q, label, marker, why);
}

/// Wait for the greeter's login form, connect QMP, and type a user's
/// credentials + submit. Returns false (with a failure reported) on trouble.
fn desktopSignIn(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, user: []const u8, pass: []const u8) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the login form never rendered", log_path);
            return false;
        }
    }
    // The login greeter must not be dismissable: clicking its (disabled)
    // close dot must NOT close it, or there would be no way to get it back.
    sleepMs(300);
    if (!try waitLogN(log_path, "gui: dots ", 1, "the greeter never logged its traffic lights", spec, polls)) return false;
    if (parseDot(readLog(log_path), "close=")) |dot| {
        _ = clickScanout(q, dot[0], dot[1]);
        sleepMs(400);
        if (countOccurrences(readLog(log_path), "gui: closed") != 0) {
            reportFailure(spec.name, "the login window was dismissed by its close dot", log_path);
            return false;
        }
    }
    if (!q.typeText(user)) {
        reportFailure(spec.name, "QMP could not type the username", log_path);
        return false;
    }
    sleepMs(100);
    _ = q.sendKey("tab");
    sleepMs(100);
    if (!q.typeText(pass)) {
        reportFailure(spec.name, "QMP could not type the passphrase", log_path);
        return false;
    }
    sleepMs(100);
    // Enter in the password field submits the form: the runtime presses
    // the next button after the field (2026-09-24).
    _ = q.sendKey("ret");
    return true;
}

/// The notices drill (`notices`): nothing is pressed from here. The
/// front door signs in three times (alice, alice again, bob); each
/// session's drill unit (noticecheck, with noticepress beside it in the
/// first) says what it found, and the lines are read here in order. The
/// first session posts and lists (the origin is the unit's name, which
/// it did not say), updates by key, is refused by every limit with its
/// reason, asks four questions (pressed, dismissed, expired, timed out)
/// and keeps one notice; a unit without the capability cannot post, nor
/// get the service's channel from init by name. alice's second session
/// finds the kept notice, without its buttons; bob's list is empty.
const NStep = struct { line: []const u8, n: usize = 1, why: []const u8 };
fn noticesSteps(spec: Spec, log_path: []const u8, polls: *u64, steps: []const NStep) !bool {
    for (steps) |st| {
        var n: u64 = 0;
        while (true) {
            sleepMs(poll_ms);
            n += 1;
            polls.* += 1;
            // No log yet is a wait like any other: the clock runs, and a
            // QEMU that never opened its log has exited (`overdue`).
            const content = readLogOwned(log_path) orelse {
                if (overdue(spec, n)) return sfail(spec, log_path, st.why);
                continue;
            };
            defer gpa.free(content);
            if (countOccurrences(content, st.line) >= st.n) break;
            if (std.mem.indexOf(u8, content, ": FAIL") != null) return sfail(spec, log_path, "a drill unit reported FAIL");
            if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) return sfail(spec, log_path, st.why);
        }
    }
    return true;
}

/// The log as `readLog` gives it, owned: the caller frees it with
/// `gpa.free`. The notices drill polls a long log many times a second.
fn readLogOwned(path: []const u8) ?[]u8 {
    const raw = cwd.readFileAlloc(io, path, gpa, .limited(4 << 20)) catch return null;
    var n: usize = 0;
    var start: usize = 0;
    var first = true;
    while (start <= raw.len) {
        const end = std.mem.indexOfScalarPos(u8, raw, start, '\n') orelse raw.len;
        if (!first) {
            raw[n] = '\n';
            n += 1;
        }
        first = false;
        // stripLine copies forward within the buffer: its output never
        // passes the input it has yet to read.
        var tmp: [4096]u8 = undefined;
        const line = raw[start..end];
        const m = stripLine(tmp[0..@min(tmp.len, line.len)], line[0..@min(tmp.len, line.len)]);
        @memcpy(raw[n .. n + m], tmp[0..m]);
        n += m;
        start = end + 1;
    }
    const skip = @min(log_skip, n);
    std.mem.copyForwards(u8, raw[0 .. n - skip], raw[skip..n]);
    return raw[0 .. n - skip];
}

/// The index of `needle` at or after `from`, waited for, in a whole
/// line: the guest's serial reaches the file a byte at a time, so a
/// line read as it is being written ends short, and the numbers a
/// caller parses out of it would be cut off too.
fn noticesWaitFrom(spec: Spec, log_path: []const u8, polls: *u64, from: usize, needle: []const u8, why: []const u8) !?usize {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLogOwned(log_path) orelse {
            if (overdue(spec, n)) {
                _ = sfail(spec, log_path, why);
                return null;
            }
            continue;
        };
        defer gpa.free(content);
        if (from <= content.len) if (std.mem.indexOfPos(u8, content, from, needle)) |at| {
            if (std.mem.indexOfScalarPos(u8, content, at, '\n') != null) return at;
        };
        if (std.mem.indexOf(u8, content, ": FAIL") != null) {
            _ = sfail(spec, log_path, "a drill unit reported FAIL");
            return null;
        }
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            _ = sfail(spec, log_path, why);
            return null;
        }
    }
}

/// "X,Y" right after `key` in the line at `at`.
fn noticesPairAfter(content: []const u8, at: usize, key: []const u8) ?[2]u32 {
    const eol = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
    const line = content[at..eol];
    const k = std.mem.indexOf(u8, line, key) orelse return null;
    var rest = line[k + key.len ..];
    const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    const x = std.fmt.parseInt(u32, rest[0..comma], 10) catch return null;
    rest = rest[comma + 1 ..];
    var end: usize = 0;
    while (end < rest.len and rest[end] >= '0' and rest[end] <= '9') end += 1;
    const y = std.fmt.parseInt(u32, rest[0..end], 10) catch return null;
    return .{ x, y };
}

/// One look at the bar's notices (the `pass`-th): a banner shows and
/// hides by itself and the count stays; a question's button on its
/// banner is clicked and the asker gets that button; the list under
/// the bell is opened, one notice cleared, then all, and the count goes.
fn noticesBarPass(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, pass: usize, shoot: bool) !bool {
    const posted = "noticecheck: display posted #";
    if (!try waitLogN(log_path, posted, pass, "the drill did not post its display check", spec, polls)) return false;
    var content = readLog(log_path);
    var base: usize = 0;
    for (0..pass) |i| base = std.mem.indexOfPos(u8, content, if (i == 0) 0 else base + 1, posted).?;
    const id_start = base + posted.len;
    var id_end = id_start;
    while (id_end < content.len and content[id_end] >= '0' and content[id_end] <= '9') id_end += 1;
    var idb: [32]u8 = undefined;
    const banner_at = std.fmt.bufPrint(&idb, "topbar: banner #{s} at ", .{content[id_start..id_end]}) catch return false;
    var hb: [40]u8 = undefined;
    const banner_hidden = std.fmt.bufPrint(&hb, "topbar: banner #{s} hidden", .{content[id_start..id_end]}) catch return false;
    const scale = if (std.mem.indexOfPos(u8, content, id_end, "at scale 1.0") == id_end + 1) "1.0" else "1.5";
    const shown_at = try noticesWaitFrom(spec, log_path, polls, base, banner_at, "the bar showed no banner for a new notice") orelse return false;
    // The question's banner: its Go button, where the bar said it is,
    // clicked at once (a screendump first could outlast the banner on a
    // loaded machine: the picture waits until after).
    _ = try noticesWaitFrom(spec, log_path, polls, base, "button go ", "the question's banner showed no button") orelse return false;
    // Where the bar last said it is: a notice posted just as the text
    // scale changed is laid out at the old scale and, a few tens of
    // milliseconds later, again at the new one (2026-12-11, the second
    // session's pass at 1.0: the first place was clicked, and missed).
    sleepMs(300);
    content = readLog(log_path);
    const go = std.mem.lastIndexOf(u8, content, "button go ").?;
    if (go < base) return sfail(spec, log_path, "find the banner's button");
    const go_at = noticesPairAfter(content, go, "button go ") orelse return sfail(spec, log_path, "parse the banner's button");
    if (!clickScanout(q, go_at[0], go_at[1])) return sfail(spec, log_path, "click the banner's button");
    _ = try noticesWaitFrom(spec, log_path, polls, base, "noticecheck: banner answered: pressed go", "notice-ask did not answer the button clicked on its banner") orelse return false;
    // The pointer over the first banner stops its time: its picture is
    // taken with it surely there, then the pointer leaves and it goes.
    content = readLog(log_path);
    const first_line = std.mem.lastIndexOf(u8, content, banner_at) orelse return false;
    const first_at = noticesPairAfter(content, first_line, " at ") orelse return sfail(spec, log_path, "parse the banner's place");
    if (!moveScanout(q, first_at[0] + 40, first_at[1] + 20)) return sfail(spec, log_path, "move over the banner");
    if (shoot) {
        sleepMs(500);
        var pb: [64]u8 = undefined;
        _ = q.screendump(std.fmt.bufPrint(&pb, check_dir ++ "/notices-banner-{s}x.ppm", .{scale}) catch return false);
    }
    if (!moveScanout(q, 20, 600)) return sfail(spec, log_path, "move off the banner");
    // The first banner goes by itself; the notice stays counted.
    _ = try noticesWaitFrom(spec, log_path, polls, base, banner_hidden, "the banner did not hide after its time") orelse return false;
    if (std.mem.indexOfPos(u8, readLog(log_path), shown_at, "topbar: notices n=0") != null) return sfail(spec, log_path, "the count went to nothing when a banner hid");
    _ = try noticesWaitFrom(spec, log_path, polls, base, "noticecheck: display: 3 in the list", "the drill did not post its notices for the list") orelse return false;
    // The bell, where the bar last said it is.
    content = readLog(log_path);
    const bell = std.mem.lastIndexOf(u8, content, "topbar: button bell cx=") orelse return sfail(spec, log_path, "find the bell");
    const bx = parseAfter(content[bell..], "cx=") orelse return sfail(spec, log_path, "parse the bell");
    const by = parseAfter(content[bell..], "cy=") orelse return sfail(spec, log_path, "parse the bell");
    if (!clickScanout(q, bx, by)) return sfail(spec, log_path, "click the bell");
    const open = try noticesWaitFrom(spec, log_path, polls, base, "topbar: list open n=3", "the bell did not open the list with the three notices") orelse return false;
    if (shoot) {
        sleepMs(300);
        var pb: [64]u8 = undefined;
        _ = q.screendump(std.fmt.bufPrint(&pb, check_dir ++ "/notices-list-{s}x.ppm", .{scale}) catch return false);
    }
    // The list logs its place, then Clear all, then each row, one line
    // at a time: its rows are waited for, not looked for in the log as
    // it stood when the first line came (2026-12-12: bob's passes take
    // no picture, so nothing slept here; under the gate's load the bar
    // was put off 7 ms after `list open`, and the log was read with
    // Clear all in it and no row yet).
    const row = try noticesWaitFrom(spec, log_path, polls, open, "topbar: list #", "the open list logged no row") orelse return false;
    content = readLog(log_path);
    const row_id_end = std.mem.indexOfScalarPos(u8, content, row + "topbar: list #".len, ' ') orelse return false;
    const clear_at = noticesPairAfter(content, row, " clear ") orelse return sfail(spec, log_path, "parse a row's clear control");
    if (!clickScanout(q, clear_at[0], clear_at[1])) return sfail(spec, log_path, "click a row's clear control");
    var cb: [48]u8 = undefined;
    const cleared = std.fmt.bufPrint(&cb, "topbar: list cleared #{s} accepted=true", .{content[row + "topbar: list #".len .. row_id_end]}) catch return false;
    _ = try noticesWaitFrom(spec, log_path, polls, base, cleared, "a row's clear control did not clear it") orelse return false;
    const all = std.mem.indexOfPos(u8, content, open, "topbar: list clear-all ") orelse return sfail(spec, log_path, "find Clear all");
    const all_at = noticesPairAfter(content, all, "clear-all ") orelse return sfail(spec, log_path, "parse Clear all");
    if (!clickScanout(q, all_at[0], all_at[1])) return sfail(spec, log_path, "click Clear all");
    _ = try noticesWaitFrom(spec, log_path, polls, base, "topbar: list cleared all (2)", "Clear all did not clear the rest") orelse return false;
    _ = try noticesWaitFrom(spec, log_path, polls, base, "topbar: notices n=0", "the count did not go when the list was cleared") orelse return false;
    if (!q.sendKey("esc")) return sfail(spec, log_path, "send Escape");
    _ = try noticesWaitFrom(spec, log_path, polls, base, "topbar: list closed", "Escape did not close the list") orelse return false;
    var db: [64]u8 = undefined;
    _ = try noticesWaitFrom(spec, log_path, polls, base, std.fmt.bufPrint(&db, "noticecheck: display cleared at scale {s}: 0 left", .{scale}) catch return false, "the drill did not see its notices cleared") orelse return false;
    return true;
}

fn noticesDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch return sfail(spec, log_path, "could not reach QEMU's QMP port");
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const first = [_]NStep{
        .{ .line = "noticesvc: noticecheck introduced (poster)", .why = "init did not introduce the drill's unit to the notice service" },
        .{ .line = "noticecheck: a list of 0 to start", .why = "alice's first session did not start with an empty list" },
        .{ .line = "noticecheck: posted #1; listed 1; origin app noticecheck", .why = "the first notice did not list with its unit's name as its origin" },
        .{ .line = "noticecheck: refused an origin of its own: an option this command does not know", .why = "a script's word for its origin was not refused" },
        .{ .line = "noticecheck: key updated in place: same id true, 1 in the list, now Step 2", .why = "a key did not update its notice in place" },
        .{ .line = "noticecheck: refused an 81-byte title: the title is longer than 80 bytes", .why = "a long title was not refused with its reason" },
        .{ .line = "noticecheck: refused a 401-byte body: the body is longer than 400 bytes", .why = "a long body was not refused with its reason" },
        .{ .line = "noticecheck: refused four buttons: a notice has at most 3 buttons", .why = "four buttons were not refused" },
        .{ .line = "noticecheck: refused a line break: the text holds a control character", .why = "a control character was not refused" },
        .{ .line = "noticecheck: refused a critical notice: only the system may post a critical notice", .why = "an application's critical notice was not refused" },
        .{ .line = "too many notices at once: this program may post 10 at a time, then 2 a second", .why = "a burst was not held to the rate" },
        .{ .line = "noticecheck: refused one more at 20 live: this program has 20 notices in the list", .why = "the per-program cap did not hold at 20" },
        .{ .line = "noticecheck: cleared 20", .why = "clearing did not clear the program's twenty" },
        .{ .line = "noticesvc: noticepress introduced (control)", .why = "the control end was not introduced" },
        .{ .line = "noticepress: posting without notices: ", .why = "the unit without the capability did not try to post" },
        .{ .line = "holds no `notices` capability", .why = "posting without the capability did not fail plainly" },
        .{ .line = "noticepress: dial noticesvc: refused", .why = "init handed the service's channel to a dial by name" },
        .{ .line = "noticepress: launch noticesvc: refused", .why = "init handed the service's channel to a launch by name" },
        .{ .line = "init: refused the channel by name; its clients are introduced: noticesvc", .n = 2, .why = "init did not say it refused the channel by name" },
        .{ .line = "noticepress: Press me from app noticecheck, buttons yes,no", .why = "the control end's rows did not carry the question with its origin and buttons" },
        .{ .line = "noticecheck: asked: pressed yes", .why = "notice-ask did not answer the button the control end pressed" },
        .{ .line = "noticecheck: asked again: dismissed", .why = "notice-ask did not answer a dismissal" },
        .{ .line = "noticecheck: asked a third time: expired", .why = "notice-ask did not answer an expiry" },
        .{ .line = "noticecheck: asked a fourth time: timed-out", .why = "notice-ask did not time out" },
        .{ .line = "topbar: button bell cx=", .why = "the bar has no bell" },
    };
    if (!try noticesSteps(spec, log_path, polls, &first)) return false;
    // The bar, at the session's scale and at 1.0: the pictures are kept.
    if (!try noticesBarPass(spec, log_path, polls, &q, 1, true)) return false;
    if (!try noticesBarPass(spec, log_path, polls, &q, 2, true)) return false;
    // Software Update as it first opens at each text scale (pictures for
    // a person to look at: nothing cut off, no scrollbar on the window).
    {
        const looks = [_][]const u8{ "1.0", "1.25", "1.5", "2.0" };
        for (looks) |sc| {
            var mark: [64]u8 = undefined;
            const m = std.fmt.bufPrint(&mark, "noticecheck: software update at {s}", .{sc}) catch unreachable;
            if (!try waitLogN(log_path, m, 1, "the drill did not open Software Update at each scale", spec, polls)) return false;
            sleepMs(2500);
            var path: [96]u8 = undefined;
            _ = q.screendump(std.fmt.bufPrint(&path, check_dir ++ "/softupdate-{s}.ppm", .{sc}) catch unreachable);
        }
    }
    const middle = [_]NStep{
        .{ .line = "notices-door: session ended for alice", .why = "alice's first session did not end" },
        .{ .line = "noticecheck: kept from before: Kept across sessions; from noticecheck; buttons 0", .why = "alice's second session did not find the notice her first kept, without its buttons" },
        .{ .line = "notices-door: session ended for alice", .n = 2, .why = "alice's second session did not end" },
        .{ .line = "noticecheck: a list of 0 to start", .n = 2, .why = "bob's session did not start with an empty list" },
    };
    if (!try noticesSteps(spec, log_path, polls, &middle)) return false;
    // bob's bar does the same.
    if (!try noticesBarPass(spec, log_path, polls, &q, 3, false)) return false;
    if (!try noticesBarPass(spec, log_path, polls, &q, 4, false)) return false;
    const last = [_]NStep{
        .{ .line = "notices-door: session ended for bob", .why = "bob's session did not end" },
    };
    if (!try noticesSteps(spec, log_path, polls, &last)) return false;
    // alice's kept notice is hers: bob's session saw none of it.
    if (countOccurrences(readLog(log_path), "noticecheck: kept from before") != 1) return sfail(spec, log_path, "a session other than alice's second found the kept notice");
    return true;
}

/// The notice preferences drill (`noticeprefs`, the notices kernel with
/// a profile of its own): alice signs in twice. In the first session
/// `prefcheck` (which holds the preferences end, as Settings does, and
/// posts as itself) is refused the rows and a press on that end; with do
/// not disturb on its notice is counted and not shown and the bell is
/// struck through; muted, its notice is neither shown nor unread; with
/// neither, one is shown. Settings' Notifications tab is clicked here,
/// at 1.5 and at 1.0: do not disturb on, prefcheck muted, do not disturb
/// off, and the bar follows. In the Terminal a long command ends with
/// the Terminal focused (no notice) and then with Settings focused (a
/// "Finished:" notice from `terminal`, whose banner raises the Terminal).
/// The second session finds do not disturb on and prefcheck muted.
fn noticePrefsDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch return sfail(spec, log_path, "could not reach QEMU's QMP port");
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const first = [_]NStep{
        .{ .line = "noticesvc: prefcheck introduced (poster)", .why = "init did not introduce prefcheck to post" },
        .{ .line = "noticesvc: prefcheck introduced (prefs)", .why = "init did not introduce prefcheck's preferences end" },
        .{ .line = "prefcheck: a session, quiet=false muted=", .why = "alice's first session did not start with the default preferences" },
        .{ .line = "prefcheck: rows on the preferences end: notice-rows: that is not this end's to ask", .why = "the preferences end was not refused the rows" },
        .{ .line = "noticesvc: prefcheck's preferences end asked for rows: refused", .why = "the service did not say it refused the rows" },
        .{ .line = "prefcheck: press on the preferences end: that is not this end's to ask", .why = "the preferences end was not refused a press" },
        .{ .line = "noticesvc: do not disturb on (by prefcheck)", .why = "do not disturb did not go on" },
        .{ .line = "topbar: bell quiet=on", .why = "the bar did not show do not disturb" },
        .{ .line = "prefcheck: quiet looked at", .why = "the drill did not post its quiet notice" },
    };
    if (!try noticesSteps(spec, log_path, polls, &first)) return false;
    var content = readLog(log_path);
    // The quiet notice: listed and counted, and no banner.
    const qid = idAfter(content, "prefcheck: quiet posted #") orelse return sfail(spec, log_path, "parse the quiet notice's id");
    var kb: [48]u8 = undefined;
    if (std.mem.indexOf(u8, content, std.fmt.bufPrint(&kb, "topbar: banner #{d} at", .{qid}) catch unreachable) != null) return sfail(spec, log_path, "a normal notice showed a banner while do not disturb was on");
    if (std.mem.indexOf(u8, content, "topbar: notices n=1 ") == null) return sfail(spec, log_path, "the quiet notice was not counted");
    _ = q.screendump(check_dir ++ "/noticeprefs-quiet-bell-1.5x.ppm");
    const muted = [_]NStep{
        .{ .line = "noticesvc: do not disturb off (by prefcheck)", .why = "do not disturb did not go off" },
        .{ .line = "noticesvc: prefcheck muted (by prefcheck; 1 muted)", .why = "the mute was not taken" },
        .{ .line = "prefcheck: muted looked at", .why = "the drill did not post its muted notice" },
        .{ .line = "prefcheck: loud posted #", .why = "the drill did not post its loud notice" },
    };
    if (!try noticesSteps(spec, log_path, polls, &muted)) return false;
    content = readLog(log_path);
    const mid = idAfter(content, "prefcheck: muted posted #") orelse return sfail(spec, log_path, "parse the muted notice's id");
    if (std.mem.indexOf(u8, content, std.fmt.bufPrint(&kb, "topbar: banner #{d} at", .{mid}) catch unreachable) != null) return sfail(spec, log_path, "a muted source's notice showed a banner");
    // Both its notices are prefcheck's: muted, neither is unread.
    if (std.mem.indexOf(u8, content, "topbar: notices n=2 unread=0") == null) return sfail(spec, log_path, "a muted source's notices were counted unread (or not listed)");
    const lid = idAfter(content, "prefcheck: loud posted #") orelse return sfail(spec, log_path, "parse the loud notice's id");
    _ = try noticesWaitFrom(spec, log_path, polls, 0, std.fmt.bufPrint(&kb, "topbar: banner #{d} at", .{lid}) catch unreachable, "a notice with neither do not disturb nor a mute showed no banner") orelse return false;

    // Settings at 1.5: the Notifications tab; do not disturb on there,
    // and prefcheck muted, and the bar follows.
    if (!try waitLogN(log_path, "prefcheck: settings at 1.5", 1, "the drill did not open Settings", spec, polls)) return false;
    const opened = std.mem.indexOf(u8, readLog(log_path), "prefcheck: settings at 1.5").?;
    // The loud notice's banner lies over Settings' tabs (769,63 496x142
    // at 1.5, the Notifications tab at 848,151) until the bar has seen
    // prefcheck clear it: a click before that is the banner's, and it
    // goes with the banner (2026-12-12, x86_64 under load: the press
    // queued for the banner's surface the millisecond it hid, and
    // Settings never had it).
    _ = try noticesWaitFrom(spec, log_path, polls, 0, std.fmt.bufPrint(&kb, "topbar: banner #{d} hidden", .{lid}) catch unreachable, "the loud notice's banner did not go when prefcheck cleared it") orelse return false;
    if (!try noticePrefsSettings(spec, log_path, polls, &q, "1.5", opened)) return false;
    const by_settings = [_]NStep{
        .{ .line = "prefcheck: Settings turned do not disturb on", .why = "Settings' switch did not turn do not disturb on" },
        .{ .line = "topbar: bell quiet=on", .n = 2, .why = "the bar did not follow Settings' do not disturb" },
    };
    if (!try noticesSteps(spec, log_path, polls, &by_settings)) return false;
    content = readLog(log_path);
    const mute_at = widgetCenter(content, "mute-prefcheck") orelse return sfail(spec, log_path, "no mute switch for prefcheck was logged");
    if (!clickScanout(&q, mute_at[0], mute_at[1])) return sfail(spec, log_path, "click prefcheck's mute switch");
    const by_settings2 = [_]NStep{
        .{ .line = "settings: prefcheck muted accepted", .why = "Settings' mute switch was not taken" },
        .{ .line = "prefcheck: Settings muted prefcheck", .why = "the service did not have prefcheck muted" },
    };
    if (!try noticesSteps(spec, log_path, polls, &by_settings2)) return false;
    sleepMs(400);
    _ = q.screendump(check_dir ++ "/noticeprefs-settings-muted-1.5x.ppm");

    // Settings at 1.0, made so in its own Personal tab (Smaller twice,
    // Apply: the window opens again at the new size), the bell struck
    // through at 1.0 in the picture; do not disturb off there.
    {
        content = readLog(log_path);
        const personal = tabCenter(content, "tabs", 0) orelse return sfail(spec, log_path, "find the Personal tab");
        const smaller_before = countOccurrences(content, "gui: widget smaller at");
        if (!clickScanout(&q, personal[0], personal[1])) return sfail(spec, log_path, "click the Personal tab");
        if (!try waitLogN(log_path, "gui: widget smaller at", smaller_before + 1, "the Personal tab showed no Smaller", spec, polls)) return false;
        for (0..2) |_| {
            const sm = widgetCenter(readLog(log_path), "smaller") orelse return sfail(spec, log_path, "parse Smaller");
            if (!clickScanout(&q, sm[0], sm[1])) return sfail(spec, log_path, "click Smaller");
            sleepMs(400);
        }
        const placed_before = countOccurrences(readLog(log_path), "gui: placed");
        const ap = widgetCenter(readLog(log_path), "apply") orelse return sfail(spec, log_path, "parse Apply");
        if (!clickScanout(&q, ap[0], ap[1])) return sfail(spec, log_path, "click Apply");
        if (!try waitLogN(log_path, "gui: placed", placed_before + 1, "Settings did not open again after Apply", spec, polls)) return false;
    }
    const reopened = std.mem.lastIndexOf(u8, readLog(log_path), "gui: placed").?;
    if (!try noticePrefsSettings(spec, log_path, polls, &q, "1.0", reopened)) return false;
    const off = [_]NStep{
        .{ .line = "prefcheck: Settings turned do not disturb off", .why = "Settings' switch did not turn do not disturb off" },
        .{ .line = "topbar: bell quiet=off", .n = 2, .why = "the bar did not follow do not disturb off" },
    };
    if (!try noticesSteps(spec, log_path, polls, &off)) return false;

    // The Terminal: a two-second threshold; a long command with it
    // focused (no notice), another with Settings focused (a notice).
    const term_up = [_]NStep{
        .{ .line = "prefcheck: terminal launched", .why = "the drill did not launch the Terminal" },
        .{ .line = "noticesvc: terminal introduced (poster)", .why = "the Terminal was not introduced to post" },
        .{ .line = "term: console up", .why = "the Terminal's window did not come up" },
        .{ .line = "msh: up, serving the console", .why = "the Terminal's shell did not come up" },
    };
    if (!try noticesSteps(spec, log_path, polls, &term_up)) return false;
    sleepMs(600); // the banner and first prompt
    if (!q.typeText("save conf/terminal.msh \"{ notify_after: 2 }\"\n")) return sfail(spec, log_path, "type the threshold");
    sleepMs(500);
    if (!q.typeText("sleep 3000\n")) return sfail(spec, log_path, "type the focused command");
    _ = try noticesWaitFrom(spec, log_path, polls, 0, "msh: a long command ended in the focused window", "a long command in the focused Terminal was not seen as watched") orelse return false;
    const before = countOccurrences(readLog(log_path), "noticesvc: #");
    if (!q.typeText("sleep 9000\n")) return sfail(spec, log_path, "type the unwatched command");
    sleepMs(300);
    if (!q.chord("alt", "tab")) return sfail(spec, log_path, "press Alt-Tab");
    _ = try noticesWaitFrom(spec, log_path, polls, 0, "term: window not focused", "Alt-Tab did not take the focus from the Terminal") orelse return false;
    const fin = try noticesWaitFrom(spec, log_path, polls, 0, "msh: a long command ended unwatched (", "a long command in an unfocused Terminal posted no notice") orelse return false;
    content = readLog(log_path);
    const fid = idAfter(content[fin..], "notice #") orelse return sfail(spec, log_path, "parse the Terminal's notice id");
    // The service's line is a domain of its own's, a line either side
    // of the shell's: waited for, not looked for in the log as the
    // shell's line left it (2026-12-12, x86_64 under load: read 1 ms
    // before it came).
    _ = try noticesWaitFrom(spec, log_path, polls, 0, std.fmt.bufPrint(&kb, "noticesvc: #{d} from terminal (normal", .{fid}) catch unreachable, "the Terminal's notice was not stamped terminal") orelse return false;
    content = readLog(log_path);
    if (countOccurrences(content, "noticesvc: #") != before + 1) return sfail(spec, log_path, "the Terminal posted other than one notice for the two commands");
    const banner = try noticesWaitFrom(spec, log_path, polls, 0, std.fmt.bufPrint(&kb, "topbar: banner #{d} close ", .{fid}) catch unreachable, "the Terminal's notice showed no banner") orelse return false;
    content = readLog(log_path);
    const body_at = noticesPairAfter(content, banner, " body ") orelse return sfail(spec, log_path, "parse the Terminal banner's body");
    _ = q.screendump(check_dir ++ "/noticeprefs-terminal-banner.ppm");
    if (!clickScanout(&q, body_at[0], body_at[1])) return sfail(spec, log_path, "click the Terminal's banner");
    const raised = [_]NStep{
        .{ .line = "topbar: notice opened terminal ok=true", .why = "the Terminal's banner did not bring the Terminal up" },
        .{ .line = "term: window focused", .why = "the Terminal did not take the focus back" },
        .{ .line = "prefcheck: the terminal posted", .why = "the service did not list the Terminal's notice" },
        .{ .line = "prefcheck: kept quiet=true muted=prefcheck", .why = "the first session did not keep its preferences" },
        .{ .line = "noticeprefs-door: session ended for alice", .why = "alice's first session did not end" },
    };
    if (!try noticesSteps(spec, log_path, polls, &raised)) return false;
    // The second session: the service reads them back, the bar comes up
    // with the bell struck through, and prefcheck finds them.
    const second = std.mem.indexOf(u8, readLog(log_path), "noticeprefs-door: session ended for alice") orelse return false;
    _ = try noticesWaitFrom(spec, log_path, polls, second, "noticesvc: preferences read: quiet=true muted=1", "the second session's service did not read the preferences back") orelse return false;
    _ = try noticesWaitFrom(spec, log_path, polls, second, "prefcheck: found quiet=true muted=prefcheck", "the second session did not find the preferences") orelse return false;
    _ = try noticesWaitFrom(spec, log_path, polls, second, "topbar: bell quiet=on", "the second session's bar did not come up with do not disturb") orelse return false;
    const last = [_]NStep{
        .{ .line = "noticeprefs-door: session ended for alice", .n = 2, .why = "alice's second session did not end" },
    };
    return try noticesSteps(spec, log_path, polls, &last);
}

/// The digits right after `key`'s first occurrence.
/// The machine notice hub drill (`noticehub`, the notices kernel with a
/// profile of its own): the network service says it is connected; the
/// drill's door posts for everyone and for administrators, a critical
/// one, a quiet one, and one withdrawn at once, and is refused what a
/// machine notice may not carry; a unit fails twice while alice's first
/// session is up and init says so to administrators. alice's first
/// session lists them as notices from the system: the failure's banner
/// shows (named "System"), do not disturb keeps the quiet one's banner
/// away and not the critical one's, the second failure (critical) shows
/// again through it, and the list is looked at (pictures at 1.5 and
/// 1.0). The door withdraws one while she is away; her second session
/// has dropped it, and the one she dismissed stays dismissed. The hub is
/// stopped; the door is introduced to it again and posts; bob's session
/// (not an administrator) subscribes to the new hub through the session
/// manager, which init introduces again, and sees no notice for
/// administrators. alice's third session, whose history names the hub's
/// last start, drops what it kept of it and says so as that, not as a
/// hub it saw start again (the first sign-in of every boot is the same).
fn noticeHubDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch return sfail(spec, log_path, "could not reach QEMU's QMP port");
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const first = [_]NStep{
        .{ .line = "noticehub: up", .why = "the notice hub did not start" },
        .{ .line = "noticehub: net introduced (poster)", .why = "init did not introduce the network service to the hub" },
        .{ .line = "noticehub: noticehub-door introduced (poster)", .why = "init did not introduce the door to the hub" },
        .{ .line = "noticehub: noticehub-door introduced (issuer)", .why = "init did not introduce the door's issuer end" },
        .{ .line = "netsvc: told the notice hub the network is connected", .why = "the network service did not say it was connected" },
        .{ .line = "noticehub-door: from the network: Connected to the network (everyone, key net)", .why = "the hub did not list the network's notice" },
        .{ .line = "noticehub-door: withdrew early: 1", .why = "a withdrawal did not take" },
        .{ .line = "noticehub-door: refused an audience of its own: audience is everyone or admins", .why = "an unknown audience was not refused" },
        .{ .line = "noticehub-door: refused a button: an option this command does not know", .why = "a machine notice with a button was not refused" },
        .{ .line = "noticehub-door: refused an 81-byte title: the title is longer than 80 bytes", .why = "a long title was not refused with its reason" },
        .{ .line = "noticehub: usersvc-noticehub introduced (issuer)", .why = "init did not introduce the session manager as the hub's issuer" },
        .{ .line = "noticehub: a subscription for administrators issued (by usersvc-noticehub)", .why = "alice's session was not given an administrator's subscription" },
        .{ .line = "noticesvc: subscribed to the machine's notices", .why = "the session's notice service did not subscribe" },
        .{ .line = "hubcheck: alice sees Administrators see this from system noticehub-door (normal, banner true)", .why = "alice's session did not list the administrators' notice from the system" },
        .{ .line = "hubcheck: alice sees A critical one from system noticehub-door (critical, banner true)", .why = "alice's session did not list the critical notice" },
        .{ .line = "hubcheck: alice sees Connected to the network from system net (normal, banner true)", .why = "alice's session did not list the network's notice" },
        .{ .line = "hubcheck: the withdrawn one is not", .why = "a withdrawn notice reached a session" },
        .{ .line = "hubcheck: failure seen: hubcrash stopped unexpectedly from system init (normal, banner true) #", .why = "init's notice of a failed unit did not reach alice's session" },
    };
    if (!try noticesSteps(spec, log_path, polls, &first)) return false;
    var content = readLog(log_path);
    const fid = idAfter(content, "hubcheck: failure seen: hubcrash stopped unexpectedly from system init (normal, banner true) #") orelse return sfail(spec, log_path, "parse the failure notice's id");
    var bb: [64]u8 = undefined;
    const from_system = std.fmt.bufPrint(&bb, "topbar: banner #{d} from the system: System", .{fid}) catch unreachable;
    // The failure's banner, named by what posted it, with the pointer
    // over it so it stays for its picture.
    const shown = try noticesWaitFrom(spec, log_path, polls, 0, from_system, "the failure's banner did not show, named as the system's") orelse return false;
    content = readLog(log_path);
    var ab: [48]u8 = undefined;
    const at_line = std.mem.lastIndexOf(u8, content[0..shown], std.fmt.bufPrint(&ab, "topbar: banner #{d} at ", .{fid}) catch unreachable) orelse return sfail(spec, log_path, "find the failure's banner");
    const at = noticesPairAfter(content, at_line, " at ") orelse return sfail(spec, log_path, "parse the failure banner's place");
    if (!moveScanout(&q, at[0] + 40, at[1] + 20)) return sfail(spec, log_path, "move over the banner");
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/noticehub-banner-1.5x.ppm");
    if (!moveScanout(&q, 20, 600)) return sfail(spec, log_path, "move off the banner");
    const quiet = [_]NStep{
        .{ .line = "hubcheck: quiet: A quiet one from system noticehub-door (normal, banner false)", .why = "do not disturb did not keep a normal machine notice's banner away" },
        .{ .line = "hubcheck: quiet: A critical one from system noticehub-door (critical, banner true)", .why = "do not disturb kept a critical machine notice's banner away" },
        .{ .line = "hubcheck: dismissed: yes", .why = "a machine notice could not be dismissed" },
        .{ .line = "hubcheck: failure now: hubcrash stopped unexpectedly from system init (critical, banner true)", .why = "the second failure did not make init's notice critical" },
    };
    if (!try noticesSteps(spec, log_path, polls, &quiet)) return false;
    // The critical update is on the screen through do not disturb:
    // shown again (its banner had gone), or its showing banner kept
    // (and made to stay, as a critical one does: lib/noticeview.zig).
    {
        content = readLog(log_path);
        _ = std.mem.indexOf(u8, content, "hubcheck: failure now:") orelse return sfail(spec, log_path, "find the critical failure");
        sleepMs(1500);
        content = readLog(log_path);
        var hb: [48]u8 = undefined;
        const hidden = std.fmt.bufPrint(&hb, "topbar: banner #{d} hidden", .{fid}) catch unreachable;
        const last_shown = std.mem.lastIndexOf(u8, content, from_system) orelse 0;
        const last_hidden = std.mem.lastIndexOf(u8, content, hidden);
        const up = if (last_hidden) |h| last_shown > h else true;
        if (!up) return sfail(spec, log_path, "the critical failure was not on the screen through do not disturb");
    }
    _ = q.screendump(check_dir ++ "/noticehub-critical-quiet-1.5x.ppm");
    // The list under the bell, at 1.5 and at 1.0.
    for ([_][]const u8{ "1.5", "1.0" }, 1..) |scale, i| {
        var mb: [48]u8 = undefined;
        if (!try waitLogN(log_path, std.fmt.bufPrint(&mb, "hubcheck: list please at {s}", .{scale}) catch unreachable, 1, "the drill did not ask for the list", spec, polls)) return false;
        sleepMs(500);
        content = readLog(log_path);
        const bell = std.mem.lastIndexOf(u8, content, "topbar: button bell cx=") orelse return sfail(spec, log_path, "find the bell");
        const bx = parseAfter(content[bell..], "cx=") orelse return sfail(spec, log_path, "parse the bell");
        const by = parseAfter(content[bell..], "cy=") orelse return sfail(spec, log_path, "parse the bell");
        if (!clickScanout(&q, bx, by)) return sfail(spec, log_path, "click the bell");
        if (!try waitLogN(log_path, "topbar: list open", i, "the bell did not open the list", spec, polls)) return false;
        sleepMs(400);
        var pb: [72]u8 = undefined;
        _ = q.screendump(std.fmt.bufPrint(&pb, check_dir ++ "/noticehub-list-{s}x.ppm", .{scale}) catch unreachable);
        if (!q.sendKey("esc")) return sfail(spec, log_path, "send Escape");
        if (!try waitLogN(log_path, "topbar: list closed", i, "Escape did not close the list", spec, polls)) return false;
    }
    const rest = [_]NStep{
        .{ .line = "noticehub-door: session ended for alice", .why = "alice's first session did not end" },
        .{ .line = "noticehub-door: withdrew all: 1", .why = "the door could not withdraw its notice for everyone" },
        .{ .line = "hubcheck: alice again sees Administrators see this", .why = "alice's second session did not keep the administrators' notice" },
        .{ .line = "hubcheck: the one withdrawn while she was away is gone", .why = "a notice withdrawn while alice was away came back" },
        .{ .line = "hubcheck: the one she dismissed stays dismissed", .why = "a dismissed machine notice came back" },
        .{ .line = "noticehub-door: session ended for alice", .n = 2, .why = "alice's second session did not end" },
        .{ .line = "noticehub-door: stopped the hub: true", .why = "the hub was not stopped" },
        .{ .line = "init: introduced again to its service: noticehub-door", .why = "init did not introduce the door to the hub again" },
        .{ .line = "noticehub-door: posted after the hub started again: #1", .why = "the door could not post to the hub started again" },
        .{ .line = "init: introduced again to its service: usersvc-noticehub", .why = "init did not introduce the session manager to the hub again" },
        .{ .line = "usersvc: the notice hub was started again; introduced to it again", .why = "the session manager did not get its issuer end again" },
        .{ .line = "noticehub: a subscription for everyone issued (by usersvc-noticehub)", .why = "bob's session was not given an everyone's subscription" },
        .{ .line = "hubcheck: bob sees After a restart from system noticehub-door", .why = "bob's session did not list the new hub's notice" },
        .{ .line = "hubcheck: bob sees no notice for administrators: 0", .why = "an administrators' notice reached bob" },
        .{ .line = "hubcheck: bob sees nothing of the hub's last start", .why = "bob's session listed a notice of the hub's last start" },
        .{ .line = "noticehub-door: session ended for bob", .why = "bob's session did not end" },
        // alice once more: her history names the hub's last start, which
        // her session's service never saw end. It drops what it kept of
        // that start, and says so as that (on the Pi on 2026-12-12 the
        // first sign-in of a boot said "the machine's notice hub started
        // again", of a hub up since the boot).
        .{ .line = "machine notices kept from an earlier start of the hub dropped, reading afresh", .why = "alice's third session did not drop what she kept of the hub's last start" },
        .{ .line = "hubcheck: alice after the restart sees After a restart from system noticehub-door", .why = "alice's third session did not list the new start's notice" },
        .{ .line = "hubcheck: alice after the restart sees nothing of the hub's last start", .why = "alice's third session kept a notice of the hub's last start" },
        .{ .line = "hubcheck: alice after the restart sees the new start's notice for administrators", .why = "alice's third session did not list the new start's notice for administrators" },
        .{ .line = "noticehub-door: session ended for alice", .n = 3, .why = "alice's third session did not end" },
    };
    if (!try noticesSteps(spec, log_path, polls, &rest)) return false;
    // No session's service watched the hub stop: none may say it saw it
    // start again.
    if (std.mem.indexOf(u8, readLog(log_path), "noticesvc: the machine's notice hub started again") != null)
        return sfail(spec, log_path, "a session's notice service said the hub started again, of a start it never watched");
    return true;
}

/// Notices across the fabric (`noticefab`, the notices kernel with two
/// profiles of its own). Node 2 (no screen) exports its machine notices
/// for everyone; its hand in the drill, a durable script node 1 reaches
/// by name through the fabric, posts a battery running low (the stand-in
/// for a power source), one for its administrators and a critical one.
/// Node 1 follows nothing at first and gets nothing; follows node 3,
/// which is not there, and says why; follows node 2 and gets its rows
/// for everyone stamped with node 2 (its critical one normal, its
/// administrators' not at all); alice's session lists them by the node,
/// and a job finishing on node 2 while she is signed in shows a banner
/// naming it (pictures of the banner and the list). Then: a withdrawal
/// there removes the row here; trusted for critical, it is critical;
/// the link service stopped and started again goes on from the hub's
/// cursor, renumbering nothing; node 2's hub started again drops its
/// rows here and reads afresh, once; node 2 exporting nothing takes its
/// rows away and sharing again brings them back; unfollowed, nothing
/// more comes.
fn runNoticeFab(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.img", .{ check_dir, spec.name });
    const disk2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.img", .{ check_dir, spec.name });
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.log", .{ check_dir, spec.name });
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.log", .{ check_dir, spec.name });
    for ([_][]const u8{ disk1, disk2, log1, log2 }) |f| cwd.deleteFile(io, f) catch {};
    try makeDisk(disk1);
    try makeDisk(disk2);

    // Node 1: the fabric seed, with a screen (the session, its bar).
    var args1: std.ArrayList([]const u8) = .empty;
    try appendBase(&args1, log1, bin, "noticefab-node1", "profile=noticefab node=1");
    try appendDisk(&args1, disk1);
    try args1.appendSlice(gpa, &.{
        "-device", gpuDevice(),
        "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
        "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
        "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
        "-netdev", "hubport,id=h1,hubid=0",
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s2,listen=127.0.0.1:{d}", .{floginPort()}),
        "-netdev", "hubport,id=h2,hubid=0,netdev=s2",
    });
    const c1 = try startQemu(args1.items);
    defer c1.kill(io);
    sleepMs(1000);

    // Node 2: joins through node 1 and exports its notices.
    var args2: std.ArrayList([]const u8) = .empty;
    try appendBase(&args2, log2, bin, "noticefab-node2", "profile=noticefabtx node=2");
    try appendDisk(&args2, disk2);
    try args2.appendSlice(gpa, &.{
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=n0,connect=127.0.0.1:{d}", .{floginPort()}),
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
    });
    const c2 = try startQemu(args2.items);
    defer c2.kill(io);

    var q = qmpConnect(qmpPort()) catch return sfail(spec, log1, "could not reach node 1's QMP port");
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const first = [_]NStep{
        .{ .line = "hublink: up (node 1; exporting everyone; following 0)", .why = "node 1's link service did not start" },
        .{ .line = "hublink: the hub's door published to the pool (exporting everyone)", .why = "node 1's link service did not publish its hub's door" },
        .{ .line = "noticefab-door: node 2 reached", .why = "node 2's hand was never reached through the fabric" },
        .{ .line = "noticefab-door: exported by node 2: everyone", .why = "node 2 does not export its notices for everyone" },
        .{ .line = "noticefab-door: a node not followed delivers nothing", .why = "a node not followed delivered notices" },
        .{ .line = "hublink: node 3: unreachable: the fabric could not reach its hub", .why = "following an absent node did not say why it had nothing" },
        .{ .line = "noticefab-door: following node 3: unreachable, audience admins, critical false", .why = "the follow list did not show node 3 unreachable" },
        .{ .line = "noticefab-door: unfollow node 3: true", .why = "node 3 could not be unfollowed" },
        .{ .line = "noticefab-door: follow node 2: true", .why = "node 2 could not be followed" },
        .{ .line = "noticehub: a relay for node 2 issued (by hublink; rows for administrators; cursor 0)", .why = "the hub issued no relay for node 2" },
        .{ .line = "hublink: node 2: connected", .why = "the link to node 2 never connected" },
        .{ .line = "noticefab-door: from node 2: Battery low (source noticefab-svc, node 2, audience admins, urgency normal)", .why = "node 2's battery notice did not arrive stamped with node 2" },
        .{ .line = "noticefab-door: from node 2: Connected to the network (source net-cluster, node 2, audience admins, urgency normal)", .why = "node 2's network notice did not arrive" },
        .{ .line = "noticefab-door: from node 2: Overheating (source noticefab-svc, node 2, audience admins, urgency normal)", .why = "node 2's critical notice was not lowered to normal" },
        .{ .line = "noticefab-door: node 2's notice for its administrators did not cross", .why = "node 2's administrators' notice crossed" },
        .{ .line = "noticefab-door: following node 2: connected, audience admins, critical false", .why = "the follow list did not show node 2 connected" },
        .{ .line = "fabcheck: alice sees Battery low from noticefab-svc on node 2 (normal, banner true)", .why = "alice's session did not list node 2's battery notice by its node" },
        .{ .line = "fabcheck: alice sees Connected to the network from net-cluster on node 2", .why = "alice's session did not list node 2's network notice" },
        .{ .line = "fabcheck: every notice from another node names node 2", .why = "a notice named the wrong node" },
        .{ .line = "fabcheck: node 2's notice for its administrators is not here", .why = "node 2's administrators' notice reached alice" },
        .{ .line = "fabcheck: a job on node 2: Finished: nightly copy", .why = "no job from node 2 reached alice's session" },
    };
    if (!try noticesSteps(spec, log1, polls, &first)) return false;
    // The job's banner, named by the node, with the pointer over it so
    // it stays for its picture.
    const shown = try noticesWaitFrom(spec, log1, polls, 0, " from node 2: backupjob on node 2", "the job's banner did not show naming node 2") orelse return false;
    var content = readLog(log1);
    const line_start = (std.mem.lastIndexOfScalar(u8, content[0..shown], '\n') orelse 0);
    const bid = idAfter(content[line_start..], "topbar: banner #") orelse return sfail(spec, log1, "parse the job banner's id");
    var ab: [48]u8 = undefined;
    const at_line = std.mem.lastIndexOf(u8, content[0..shown], std.fmt.bufPrint(&ab, "topbar: banner #{d} at ", .{bid}) catch unreachable) orelse return sfail(spec, log1, "find the job's banner");
    const at = noticesPairAfter(content, at_line, " at ") orelse return sfail(spec, log1, "parse the job banner's place");
    if (!moveScanout(&q, at[0] + 40, at[1] + 20)) return sfail(spec, log1, "move over the banner");
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/noticefab-banner.ppm");
    if (!moveScanout(&q, 20, 600)) return sfail(spec, log1, "move off the banner");
    // The list under the bell: node 2's notices by their node.
    if (!try waitLogN(log1, "fabcheck: list please", 1, "the drill did not ask for the list", spec, polls)) return false;
    sleepMs(500);
    content = readLog(log1);
    const bell = std.mem.lastIndexOf(u8, content, "topbar: button bell cx=") orelse return sfail(spec, log1, "find the bell");
    const bx = parseAfter(content[bell..], "cx=") orelse return sfail(spec, log1, "parse the bell");
    const by = parseAfter(content[bell..], "cy=") orelse return sfail(spec, log1, "parse the bell");
    if (!clickScanout(&q, bx, by)) return sfail(spec, log1, "click the bell");
    if (!try waitLogN(log1, "topbar: list open", 1, "the bell did not open the list", spec, polls)) return false;
    sleepMs(400);
    _ = q.screendump(check_dir ++ "/noticefab-list.ppm");
    if (!q.sendKey("esc")) return sfail(spec, log1, "send Escape");
    if (!try waitLogN(log1, "topbar: list closed", 1, "Escape did not close the list", spec, polls)) return false;
    const rest = [_]NStep{
        .{ .line = "noticefab-door: session ended for alice", .why = "alice's session did not end" },
        .{ .line = "noticefab-door: a withdrawal on node 2 removed its row here", .why = "a withdrawal on node 2 did not reach node 1" },
        .{ .line = "noticefab-door: trusted: Overheating (source noticefab-svc, node 2, audience admins, urgency critical)", .why = "trusted for critical, node 2's critical notice was not critical" },
        .{ .line = "noticefab-door: stopped the link service: true", .why = "the link service was not stopped" },
        .{ .line = "hublink: up (node 1; exporting everyone; following 1)", .why = "the link service did not start again with its follow" },
        .{ .line = "noticefab-door: the link service started again; nothing came twice: 1 rows", .why = "a row came twice after the link service started again" },
        .{ .line = "noticefab-door: nothing was renumbered", .why = "a row was renumbered after the link service started again" },
        .{ .line = "hublink: node 2: its hub started again; its rows here dropped, reading afresh", .why = "node 1 did not see node 2's hub start again" },
        .{ .line = "noticefab-door: from node 2 again: After a restart (source noticefab-svc, node 2", .why = "nothing came from node 2's hub started again" },
        .{ .line = "noticefab-door: the last start's rows went", .why = "rows of node 2's hub's last start stayed" },
        .{ .line = "noticefab-door: nothing came twice after node 2's hub started again: 1", .why = "a row came twice after node 2's hub started again" },
        .{ .line = "noticefab-door: node 2 exports: off", .why = "node 2 could not stop exporting" },
        .{ .line = "noticefab-door: node 2 shares nothing now; its rows here went", .why = "node 2's rows stayed when it stopped sharing" },
        .{ .line = "noticefab-door: following node 2: refused, audience admins, critical true, cursor 0, error that node does not share its notices", .why = "the follow list did not say node 2 shares nothing" },
        .{ .line = "noticefab-door: shared again: After a restart", .why = "node 2's rows did not come back when it shared them again" },
        .{ .line = "noticefab-door: unfollow node 2: true", .why = "node 2 could not be unfollowed" },
        .{ .line = "noticefab-door: unfollowed, node 2's rows went", .why = "node 2's rows stayed after unfollowing" },
        .{ .line = "noticefab-door: unfollowed, node 2 delivers nothing", .why = "node 2 delivered after unfollowing" },
    };
    if (!try noticesSteps(spec, log1, polls, &rest)) return false;
    const verdict = watch(log1, spec, spec.extra, polls);
    if (!verdict.ok) {
        reportFailure(spec.name, verdict.why, log1);
        return false;
    }
    return true;
}

fn idAfter(content: []const u8, key: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, content, key) orelse return null;
    var end = at + key.len;
    while (end < content.len and content[end] >= '0' and content[end] <= '9') end += 1;
    return std.fmt.parseInt(u64, content[at + key.len .. end], 10) catch null;
}

/// Notices set for a later time (`noticetime`, the notices kernel with a
/// profile of its own): alice signs in twice. In the first session
/// timecheck starts timepost, which sets a notice three seconds on and
/// exits; it comes as timepost's. One set and cancelled never comes; one
/// set for a time of day six seconds on comes. With do not disturb on,
/// the Clock is opened here: its Timer tab, six seconds typed and
/// started, the window closed; the timer's notice comes as the Clock's
/// with a banner, and its Dismiss (the service's own button) is clicked
/// here and works. The Clock again: an alarm added at 07:00, which the
/// control end lists. The Clock at 1.0: its tabs looked at. What the
/// first session leaves comes in the second, and the alarm is still
/// waiting there. Pictures of every tab at 1.5 and of Timer and Alarms
/// at 1.0, and of the timer's banner.
fn noticeTimeDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch return sfail(spec, log_path, "could not reach QEMU's QMP port");
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const first = [_]NStep{
        .{ .line = "noticesvc: timecheck introduced (poster)", .why = "init did not introduce timecheck to post" },
        .{ .line = "timecheck: first session", .why = "alice's first session did not start as the first" },
        .{ .line = "timepost: set #", .why = "the script did not set its notice" },
        .{ .line = "timepost: refused an alarm: only a program whose unit file lets it set alarms", .why = "a unit without `alarms: true` was not refused an alarm" },
        .{ .line = "timepost: sees 1 waiting of its own; cancelled another's: 0", .why = "a poster saw another's waiting, or cancelled it" },
        .{ .line = "timepost: done", .why = "the script did not end" },
        .{ .line = "timecheck: Tea is ready came from timepost (banner true, timepost running false)", .why = "the script's notice did not come as its own, with a banner, after it ended" },
        .{ .line = "timecheck: cancelled the other's 1", .why = "the control end could not cancel another's" },
        .{ .line = "timecheck: cancelled 1", .why = "a notice set for later could not be cancelled" },
        .{ .line = "timecheck: the cancelled one never came", .why = "a cancelled notice came" },
        .{ .line = "timecheck: the time of day came from timecheck (late false)", .why = "a notice set for a time of day did not come on time" },
        .{ .line = "timecheck: listed Wake at 07:00 weekdays from timecheck", .why = "the control end did not list the weekday alarm" },
        .{ .line = "timecheck: refused an alarm: only a program whose unit file lets it set alarms", .why = "timecheck was not refused an alarm" },
        .{ .line = "timecheck: refused a wait that is not one", .why = "a wait that is not one was taken" },
        .{ .line = "timecheck: refused a time that is not one", .why = "a time that is not one was taken" },
        .{ .line = "noticesvc: do not disturb on (by timecheck)", .why = "do not disturb did not go on" },
    };
    if (!try noticesSteps(spec, log_path, polls, &first)) return false;
    var content = readLog(log_path);
    // The script ended before its notice came, and the notice came as its.
    {
        const done_at = std.mem.indexOf(u8, content, "timepost: done").?;
        const due_at = std.mem.indexOf(u8, content, "from timepost came due as #") orelse return sfail(spec, log_path, "the service did not say timepost's notice came due");
        if (due_at < done_at) return sfail(spec, log_path, "timepost's notice came before the script ended");
        const id = idAfter(content, "from timepost came due as #") orelse return sfail(spec, log_path, "parse the notice's id");
        var kb: [48]u8 = undefined;
        _ = try noticesWaitFrom(spec, log_path, polls, 0, std.fmt.bufPrint(&kb, "topbar: banner #{d} at", .{id}) catch unreachable, "the script's notice showed no banner") orelse return false;
    }

    // The Clock, for the timer, at 1.5.
    const timer_from = try noticesWaitFrom(spec, log_path, polls, 0, "timecheck: clock open for the timer", "the Clock was not opened for the timer") orelse return false;
    _ = try noticesWaitFrom(spec, log_path, polls, timer_from, "gui: tab tabs 2 at", "the Clock did not lay out its tabs") orelse return false;
    sleepMs(900);
    _ = q.screendump(check_dir ++ "/noticetime-clock-1.5x.ppm");
    content = readLog(log_path);
    const timer_tab = tabCenter(content, "tabs", 1) orelse return sfail(spec, log_path, "find the Timer tab");
    if (!clickScanout(&q, timer_tab[0], timer_tab[1])) return sfail(spec, log_path, "click the Timer tab");
    _ = try noticesWaitFrom(spec, log_path, polls, timer_from, "gui: widget tsec-0 at", "the Timer tab showed no seconds field") orelse return false;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/noticetime-timer-1.5x.ppm");
    content = readLog(log_path);
    const secs = widgetCenter(content, "tsec-0") orelse return sfail(spec, log_path, "parse the seconds field");
    if (!clickScanout(&q, secs[0], secs[1])) return sfail(spec, log_path, "click the seconds field");
    sleepMs(300);
    if (!q.typeText("6")) return sfail(spec, log_path, "type the seconds");
    sleepMs(300);
    const start = widgetCenter(readLog(log_path), "start") orelse return sfail(spec, log_path, "parse Start");
    if (!clickScanout(&q, start[0], start[1])) return sfail(spec, log_path, "click Start");
    _ = try noticesWaitFrom(spec, log_path, polls, timer_from, "clockapp: timer started for 6 s", "Start did not set the timer") orelse return false;
    sleepMs(900);
    _ = q.screendump(check_dir ++ "/noticetime-timer-running-1.5x.ppm");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close the Clock");
    _ = try noticesWaitFrom(spec, log_path, polls, timer_from, "clockapp: closed", "the Clock did not close") orelse return false;
    // Its notice comes with the window gone, through do not disturb.
    const timer_at = try noticesWaitFrom(spec, log_path, polls, timer_from, "timecheck: Timer #", "the timer's notice never came") orelse return false;
    content = readLog(log_path);
    const timer_id = idAfter(content[timer_at..], "timecheck: Timer #") orelse return sfail(spec, log_path, "parse the timer's id");
    if (std.mem.indexOfPos(u8, content, timer_at, "came from clockapp with do not disturb on (banner true, buttons 1, clock running false)") == null) return sfail(spec, log_path, "the timer's notice was not the Clock's, with a banner through do not disturb and its Dismiss, after the Clock closed");
    var kb: [64]u8 = undefined;
    const banner_at = try noticesWaitFrom(spec, log_path, polls, timer_from, std.fmt.bufPrint(&kb, "topbar: banner #{d} at", .{timer_id}) catch unreachable, "the timer's notice showed no banner with do not disturb on") orelse return false;
    var bb: [64]u8 = undefined;
    const btn_at = try noticesWaitFrom(spec, log_path, polls, banner_at, std.fmt.bufPrint(&bb, "topbar: banner #{d} button dismiss ", .{timer_id}) catch unreachable, "the timer's banner showed no Dismiss") orelse return false;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/noticetime-timer-banner.ppm");
    content = readLog(log_path);
    const dismiss = noticesPairAfter(content, btn_at, "button dismiss ") orelse return sfail(spec, log_path, "parse the banner's Dismiss");
    if (!clickScanout(&q, dismiss[0], dismiss[1])) return sfail(spec, log_path, "click Dismiss");
    const dismissed = [_]NStep{
        .{ .line = "timecheck: the timer's Dismiss worked with the Clock closed", .why = "the service's Dismiss did not dismiss the timer's notice" },
        .{ .line = "noticesvc: do not disturb off (by timecheck)", .why = "do not disturb did not go off" },
    };
    if (!try noticesSteps(spec, log_path, polls, &dismissed)) return false;

    // The Clock, for an alarm: 07:00, as the field has it.
    const alarm_from = try noticesWaitFrom(spec, log_path, polls, 0, "timecheck: clock open for an alarm", "the Clock was not opened for an alarm") orelse return false;
    _ = try noticesWaitFrom(spec, log_path, polls, alarm_from, "gui: tab tabs 2 at", "the Clock did not lay out its tabs again") orelse return false;
    sleepMs(700);
    content = readLog(log_path);
    const alarms_tab = tabCenter(content, "tabs", 2) orelse return sfail(spec, log_path, "find the Alarms tab");
    if (!clickScanout(&q, alarms_tab[0], alarms_tab[1])) return sfail(spec, log_path, "click the Alarms tab");
    _ = try noticesWaitFrom(spec, log_path, polls, alarm_from, "gui: widget add at", "the Alarms tab showed no Add alarm") orelse return false;
    sleepMs(500);
    const add = widgetCenter(readLog(log_path), "add") orelse return sfail(spec, log_path, "parse Add alarm");
    if (!clickScanout(&q, add[0], add[1])) return sfail(spec, log_path, "click Add alarm");
    _ = try noticesWaitFrom(spec, log_path, polls, alarm_from, "clockapp: alarm 07:00 none set as #", "Add alarm did not set the alarm") orelse return false;
    sleepMs(1500);
    _ = q.screendump(check_dir ++ "/noticetime-alarms-1.5x.ppm");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close the Clock again");
    _ = try noticesWaitFrom(spec, log_path, polls, alarm_from, "clockapp: closed", "the Clock did not close again") orelse return false;
    const listed = [_]NStep{
        .{ .line = "timecheck: clockapp's alarm is waiting: 07:00 none (alarm true, snooze 10)", .why = "the control end did not list the Clock's alarm" },
    };
    if (!try noticesSteps(spec, log_path, polls, &listed)) return false;

    // The Clock at 1.0: Timer and Alarms.
    const small_from = try noticesWaitFrom(spec, log_path, polls, 0, "timecheck: clock open at 1.0", "the Clock was not opened at 1.0") orelse return false;
    _ = try noticesWaitFrom(spec, log_path, polls, small_from, "gui: tab tabs 2 at", "the Clock did not lay out its tabs at 1.0") orelse return false;
    sleepMs(900);
    _ = q.screendump(check_dir ++ "/noticetime-clock-1.0x.ppm");
    content = readLog(log_path);
    const t1 = tabCenter(content, "tabs", 1) orelse return sfail(spec, log_path, "find the Timer tab at 1.0");
    if (!clickScanout(&q, t1[0], t1[1])) return sfail(spec, log_path, "click the Timer tab at 1.0");
    _ = try noticesWaitFrom(spec, log_path, polls, small_from, "gui: widget tsec-0 at", "the Timer tab at 1.0 showed no seconds field") orelse return false;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/noticetime-timer-1.0x.ppm");
    const t2 = tabCenter(readLog(log_path), "tabs", 2) orelse return sfail(spec, log_path, "find the Alarms tab at 1.0");
    if (!clickScanout(&q, t2[0], t2[1])) return sfail(spec, log_path, "click the Alarms tab at 1.0");
    _ = try noticesWaitFrom(spec, log_path, polls, small_from, "gui: widget add at", "the Alarms tab at 1.0 showed no Add alarm") orelse return false;
    sleepMs(700);
    _ = q.screendump(check_dir ++ "/noticetime-alarms-1.0x.ppm");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close the Clock at 1.0");
    _ = try noticesWaitFrom(spec, log_path, polls, small_from, "clockapp: closed", "the Clock did not close at 1.0") orelse return false;

    const last = [_]NStep{
        .{ .line = "timecheck: first session done", .why = "the first session did not leave its notice for the next" },
        .{ .line = "noticetime-door: session ended for alice", .why = "alice's first session did not end" },
        .{ .line = "timecheck: second session", .why = "alice's second session did not start as the second" },
        .{ .line = " notices set for later read", .why = "the second session did not read what the first left waiting" },
        .{ .line = "timecheck: Survives came in the second session from timecheck", .why = "what the first session left did not come in the second" },
        .{ .line = "timecheck: clockapp's alarm survived: 07:00", .why = "the Clock's alarm did not survive sign-out" },
        .{ .line = "timecheck: Wake survived: 07:00 weekdays", .why = "the weekday alarm did not survive sign-out" },
        .{ .line = "timecheck: cancelled 2; 0 waiting", .why = "the control end could not cancel what survived" },
        .{ .line = "noticetime-door: session ended for alice", .n = 2, .why = "alice's second session did not end" },
    };
    if (!try noticesSteps(spec, log_path, polls, &last)) return false;
    content = readLog(log_path);
    // What the first session left came in the second, not before it ended.
    {
        const ended = std.mem.indexOf(u8, content, "noticetime-door: session ended for alice").?;
        const came = std.mem.lastIndexOf(u8, content, "from timecheck came due as #") orelse return sfail(spec, log_path, "the service did not say the kept notice came due");
        if (came < ended) return sfail(spec, log_path, "the notice left for the second session came in the first");
    }
    // The update checker never asked a server here: its switch is off.
    if (std.mem.indexOf(u8, content, "updcheck: automatic checks are off") == null and std.mem.indexOf(u8, content, "updcheck: not an administrator's session") == null) return sfail(spec, log_path, "the update checker did not say why it does not check");
    if (std.mem.indexOf(u8, content, "updcheck: checked") != null) return sfail(spec, log_path, "the update checker checked on a drill machine");
    return true;
}

/// Settings, opened by prefcheck at `scale`: its Notifications tab
/// clicked, a picture of it, and its do-not-disturb switch clicked.
fn noticePrefsSettings(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, scale: []const u8, from: usize) !bool {
    _ = try noticesWaitFrom(spec, log_path, polls, from, "gui: tab tabs 4 at", "Settings did not lay out its Notifications tab") orelse return false;
    const tab = tabCenter(readLog(log_path), "tabs", 4) orelse return sfail(spec, log_path, "find the Notifications tab");
    const dnd_before = countOccurrences(readLog(log_path), "gui: widget dnd at");
    if (!clickScanout(q, tab[0], tab[1])) return sfail(spec, log_path, "click the Notifications tab");
    if (!try waitLogN(log_path, "gui: widget dnd at", dnd_before + 1, "the Notifications tab showed no do-not-disturb switch", spec, polls)) return false;
    sleepMs(400);
    var pb: [80]u8 = undefined;
    _ = q.screendump(std.fmt.bufPrint(&pb, check_dir ++ "/noticeprefs-settings-{s}x.ppm", .{scale}) catch unreachable);
    const dnd = widgetCenter(readLog(log_path), "dnd") orelse return sfail(spec, log_path, "parse the do-not-disturb switch");
    if (!clickScanout(q, dnd[0], dnd[1])) return sfail(spec, log_path, "click the do-not-disturb switch");
    return true;
}

/// The composed desktop drill (`guishell`) — the full integration test. A
/// graphical login opens a session that runs, together on one compositor,
/// the top bar + the dock (both resident) and launches app windows on
/// demand. The host signs in as alice (an admin), the desktop comes up (the
/// bar applies her saved scale to the whole session), the dock launches the
/// settings app (admin-editable) and a demo window, and the top bar's system
/// menu logs her out — tearing the whole session down.
/// Is the window the top bar last named as active this one?
fn activeIs(content: []const u8, title: []const u8) bool {
    const key = "topbar: active ";
    const at = std.mem.lastIndexOf(u8, content, key) orelse return false;
    return std.mem.startsWith(u8, content[at + key.len ..], title);
}

/// The drill's picture: a 6 by 4 PNG (colour type 2), blue 200 in every
/// pixel, as the numbers `to-bytes` takes, in three runs.
const drill_png = [3][]const u8{
    "137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 6, 0, 0, 0, 4, 8, 2, 0, 0, 0, 34, 102, 217, 20, 0, 0, 0, 57, 73",
    "68, 65, 84, 120, 218, 13, 200, 65, 1, 0, 48, 12, 2, 49, 228, 84, 4, 34, 42, 7, 57, 21, 129, 136, 147, 181, 229, 25, 73, 140, 88, 17, 113, 2, 33, 153, 49, 107",
    "98, 206, 224, 95, 97, 194, 134, 132, 11, 228, 87, 153, 178, 37, 229, 10, 229, 1, 190, 32, 36, 145, 160, 171, 180, 145, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130",
};

fn guishellDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // Before anyone signs in the form's clock is the system's: its
    // default zone and locale, put in force on the locale service by
    // the form itself. On the Pi it showed UTC, asking for "en-US" and
    // no zone at all (2026-12-11); a form that does that again fails here.
    if (!try waitLogN(log_path, "gui: zone America/Chicago (the system default); the fixed instant 1797000138 reads 8:42:18", 1, "the sign-in form did not take the system's default time zone", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: locale en-US (the system default)", 1, "the sign-in form did not take the system's default locale", spec, polls)) return false;
    if (!try desktopSignIn(spec, log_path, polls, &q, "alice", "alice-pass")) return false;
    // The desktop comes up: top bar + dock (eager), and the bar applies the
    // user's saved scale (1.5, seeded on first login) to the whole session.
    if (!try waitLogN(log_path, "topbar: ready", 1, "the desktop top bar never came up", spec, polls)) return false;
    // Alice has chosen no zone, and the drills' system default is
    // America/Chicago (boot/conf/system.msh): the session shows Chicago's
    // time, a known instant (2026-12-11 14:42:18 UTC) as 8:42:18 AM. On
    // the Pi the bar showed UTC: its read of the system's settings went
    // through the update checker's buffer on a shared view (2026-12-11).
    if (!try waitLogN(log_path, "topbar: zone America/Chicago (the system default); the fixed instant 1797000138 reads 8:42:18", 1, "the session did not take the system's default time zone", spec, polls)) return false;
    // Twice: the sign-in form's, then the session's.
    if (!try waitLogN(log_path, "locale: zone America/Chicago", 2, "the system's default zone did not reach the locale service", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: ready", 1, "the desktop dock never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, sessionFontLine(), 1, "the top bar did not apply the user's scale at login", spec, polls)) return false;
    sleepMs(500);
    // The dock logs its pills just after `ready`; under load the serial
    // line can land after a fixed pause (x86_64, 2026-12-10), so wait
    // for the pill this parses rather than for time.
    if (!try waitLogN(log_path, "dock: item 1 cx=", 1, "the dock never logged its Demo pill", spec, polls)) return false;
    // Launch the demo window FIRST (a small window near the top-left, so the
    // dock stays clear for the next click), from pill 1 ("Demo"); the
    // settings app (pill 0) comes after.
    const dem = parseDockItem(readLog(log_path), 1) orelse {
        reportFailure(spec.name, "could not parse the dock's Demo pill", log_path);
        return false;
    };
    if (!clickScanout(&q, dem[0], dem[1])) {
        reportFailure(spec.name, "QMP could not click the Demo pill", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "dock: activate win-demo", 1, "the Demo pill did not launch the demo window", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: ready", 2, "the demo window never opened", spec, polls)) return false;
    // The dock polls init and lights the pill's running dot once the app is up.
    if (!try waitLogN(log_path, "dock: running win-demo=true", 1, "the dock did not mark the launched app running", spec, polls)) return false;
    sleepMs(500);
    // Minimize the demo window with its amber traffic-light dot: the window
    // hides but the app keeps running.
    const dot = parseDot(readLog(log_path), "min=") orelse {
        reportFailure(spec.name, "could not parse the demo window's minimize dot", log_path);
        return false;
    };
    if (!clickScanout(&q, dot[0], dot[1])) {
        reportFailure(spec.name, "QMP could not click the minimize dot", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "gui: minimized", 1, "the amber dot did not minimize the window", spec, polls)) return false;
    sleepMs(500);
    // Click the Demo pill again: it restores the running window (rather than
    // relaunching), and the app repaints.
    const dem2 = parseDockItem(readLog(log_path), 1) orelse {
        reportFailure(spec.name, "could not re-parse the dock's Demo pill", log_path);
        return false;
    };
    if (!clickScanout(&q, dem2[0], dem2[1])) {
        reportFailure(spec.name, "QMP could not click the Demo pill to restore", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "gui: restored", 1, "the dock pill did not restore the minimized window", spec, polls)) return false;
    // A restore must NOT open a fresh window: only the running app receives
    // the restore event, so no new "gui: ready" appears — still two windows
    // (the demo and, earlier, settings' first render is yet to come).
    if (countOccurrences(readLog(log_path), "gui: ready") != 2) {
        reportFailure(spec.name, "restoring the window opened a new one instead", log_path);
        return false;
    }
    // The pill toggles: clicked with the window in front it hides the
    // window (the app parks as after the amber dot), clicked once more it
    // brings it back (2026-09-24).
    sleepMs(500);
    if (!clickScanout(&q, dem2[0], dem2[1])) return sfail(spec, log_path, "click the Demo pill to hide");
    if (!try waitLogN(log_path, "gui: minimized", 2, "the pill did not hide the window in front", spec, polls)) return false;
    sleepMs(500);
    if (!clickScanout(&q, dem2[0], dem2[1])) return sfail(spec, log_path, "click the Demo pill to bring the window back");
    if (!try waitLogN(log_path, "gui: restored", 2, "the pill did not bring the hidden window back", spec, polls)) return false;
    sleepMs(500);
    // Minimize it again and switch to it with Alt-Tab: the only window on
    // the desktop is hidden, so the switch must restore it (unhide, raise,
    // repaint) rather than land on the titleless bar or dock, and again
    // without opening a fresh window.
    const dot2 = parseDot(readLog(log_path), "min=") orelse {
        reportFailure(spec.name, "could not re-parse the demo window's minimize dot", log_path);
        return false;
    };
    const mins2 = countOccurrences(readLog(log_path), "gui: minimized");
    if (!clickScanout(&q, dot2[0], dot2[1])) {
        reportFailure(spec.name, "QMP could not click the minimize dot again", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "gui: minimized", mins2 + 1, "the amber dot did not minimize the window a second time", spec, polls)) return false;
    sleepMs(300);
    const restores2 = countOccurrences(readLog(log_path), "gui: restored");
    if (!q.chord("alt", "tab")) return sfail(spec, log_path, "send Alt-Tab");
    if (!try waitLogN(log_path, "comp: switch restored", 1, "Alt-Tab did not restore the minimized window", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: restored", restores2 + 1, "the restored window did not repaint after Alt-Tab", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "gui: ready") != 2) {
        reportFailure(spec.name, "Alt-Tab restore opened a new window instead", log_path);
        return false;
    }
    sleepMs(500);
    // Maximize the demo with its green traffic-light: the window fills the
    // work area (the runtime re-logs the dots at the new geometry), then a
    // second click restores it to where it was.
    const gdot = parseDot(readLog(log_path), "max=") orelse {
        reportFailure(spec.name, "could not parse the demo window's maximize dot", log_path);
        return false;
    };
    if (!clickScanout(&q, gdot[0], gdot[1])) {
        reportFailure(spec.name, "QMP could not click the maximize dot", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "gui: maximized", 1, "the green dot did not maximize the window", spec, polls)) return false;
    sleepMs(500);
    const gdot2 = parseDot(readLog(log_path), "max=") orelse {
        reportFailure(spec.name, "could not parse the maximized window's maximize dot", log_path);
        return false;
    };
    if (!clickScanout(&q, gdot2[0], gdot2[1])) {
        reportFailure(spec.name, "QMP could not click the maximize dot to restore", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "gui: unmaximized", 1, "a second green-dot click did not restore the window size", spec, polls)) return false;
    sleepMs(500);
    // Close the demo with its red traffic-light: the app exits, and the dock
    // — polling init, not tracking the launch — clears the pill's running dot
    // on its own within a tick.
    const cdot = parseDot(readLog(log_path), "close=") orelse {
        reportFailure(spec.name, "could not parse the demo window's close dot", log_path);
        return false;
    };
    if (!clickScanout(&q, cdot[0], cdot[1])) {
        reportFailure(spec.name, "QMP could not click the demo's close dot", log_path);
        return false;
    }
    // Keep pointer input arriving while the app exits, for longer than the
    // dock's one-second tick: the refresh must land during the motion, not
    // depend on an idle input queue or a second click on the dock. The
    // dock is a legacy surface: a held right button delivers motion
    // without launching an app (plain hover is intentionally not routed).
    if (!moveScanout(&q, dem[0], dem[1]) or !q.sendButton("right", true)) return sfail(spec, log_path, "start dock motion");
    for (0..150) |i| {
        if (!moveScanout(&q, dem[0] + @as(u32, @intCast(i % 2)), dem[1])) return sfail(spec, log_path, "move over dock during exit");
        sleepMs(10);
    }
    if (!q.sendButton("right", false)) return sfail(spec, log_path, "end dock motion");
    if (countOccurrences(readLog(log_path), "dock: running win-demo=false") != 1) return sfail(spec, log_path, "dock refresh stalled during pointer activity");
    sleepMs(500);
    // Then the settings app (pill 0). At this scale it is a tall window that
    // covers the dock — fine, we are done clicking the dock. alice is an
    // admin, so settings reports so.
    const set = parseDockItem(readLog(log_path), 0) orelse {
        reportFailure(spec.name, "could not parse the dock's Settings pill", log_path);
        return false;
    };
    if (!clickScanout(&q, set[0], set[1])) {
        reportFailure(spec.name, "QMP could not click the Settings pill", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "dock: activate settings", 1, "the Settings pill did not launch the app", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: ready", 3, "the settings window never opened", spec, polls)) return false;
    if (!try waitLogN(log_path, "settings: admin=true", 1, "the admin's settings did not detect admin", spec, polls)) return false;
    sleepMs(1500); // let settings fully render and allocate before the next launch
    _ = q.screendump(check_dir ++ "/settings.ppm");
    // Shell exit must not stop the terminal's window event loop. Close its
    // remaining window, then open Files (the reported font-exhaustion path).
    const terminal = parseDockItem(readLog(log_path), 3) orelse return sfail(spec, log_path, "parse Terminal pill");
    if (!clickScanout(&q, terminal[0], terminal[1])) return sfail(spec, log_path, "launch Terminal");
    if (!try waitLogN(log_path, "term: console up", 1, "terminal did not open", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: running terminal=true", 1, "shell did not start", spec, polls)) return false;
    sleepMs(500);
    // A running app's pill brings its window to the front: Settings is
    // behind the Terminal now, so its pill raises it, and the Terminal's
    // raises the Terminal again (whose window must have a title for the
    // dock to find it, or the click is a launch that raises nothing).
    {
        const raised = countOccurrences(readLog(log_path), "comp: surface raised");
        if (!clickScanout(&q, set[0], set[1])) return sfail(spec, log_path, "click the Settings pill");
        if (!try waitLogN(log_path, "comp: toggle Settings: raise", 1, "the Settings pill did not raise its window from behind the Terminal", spec, polls)) return false;
        if (!try waitLogN(log_path, "comp: surface raised", raised + 1, "the Settings pill's toggle did not restack", spec, polls)) return false;
        sleepMs(300);
        if (!clickScanout(&q, terminal[0], terminal[1])) return sfail(spec, log_path, "click the Terminal pill");
        if (!try waitLogN(log_path, "comp: toggle Terminal: raise", 1, "the Terminal pill did not raise its window", spec, polls)) return false;
        if (!try waitLogN(log_path, "comp: surface raised", raised + 2, "the Terminal pill's toggle did not restack", spec, polls)) return false;
        sleepMs(300);
    }
    // A script's path typed as a command runs it as a program (`run mshrun`
    // found in the system store, which this shell was not given before),
    // its path past the 24 bytes a boot message carries, and the words
    // after it its `$args`.
    if (!q.typeText("mkdir state; write state/zz-a-script-with-a-long-name.msh \"log (\\$args | join \\$args.0)\"") or !q.sendKey("ret")) return sfail(spec, log_path, "write a script");
    sleepMs(500);
    if (!q.typeText("state/zz-a-script-with-a-long-name.msh x drill ok") or !q.sendKey("ret")) return sfail(spec, log_path, "run a script by its path");
    sleepMs(1500);
    _ = q.screendump(check_dir ++ "/guishell-script-path.ppm");
    if (!try waitLogN(log_path, "xxdrillxok", 1, "a script typed as a command did not run with its arguments", spec, polls)) return false;
    sleepMs(300);
    if (!q.typeText("write zz-one.txt \"First Files document\"; write zz-two.txt \"Second Files document\"") or !q.sendKey("ret")) return sfail(spec, log_path, "seed Files handoff documents");
    sleepMs(700);
    // A picture: a 6 by 4 PNG whose every pixel has 200 of blue, written
    // as bytes from the prompt. (One file more and the listing scrolls,
    // and the rows below are clicked by where they are.)
    // In three lines: a prompt's line holds a few hundred characters.
    if (!q.typeText("let a = [" ++ drill_png[0] ++ "]") or !q.sendKey("ret")) return sfail(spec, log_path, "seed the picture");
    sleepMs(500);
    if (!q.typeText("let b = [" ++ drill_png[1] ++ "]") or !q.sendKey("ret")) return sfail(spec, log_path, "seed the picture");
    sleepMs(500);
    if (!q.typeText("write zy-pic.png (to-bytes ($a + $b + [" ++ drill_png[2] ++ "]))") or !q.sendKey("ret")) return sfail(spec, log_path, "seed the picture");
    sleepMs(700);
    if (!q.typeText("exit")) return sfail(spec, log_path, "type exit");
    _ = q.sendKey("ret");
    if (!try waitLogN(log_path, "dock: running terminal=false", 1, "shell did not exit", spec, polls)) return false;
    const term_close = parseDot(readLog(log_path), "close=") orelse return sfail(spec, log_path, "parse Terminal close dot");
    if (!clickScanout(&q, term_close[0], term_close[1])) return sfail(spec, log_path, "close exited Terminal");
    if (!try waitLogN(log_path, "term: window closed", 1, "exited Terminal stopped pumping window input", spec, polls)) return false;
    sleepMs(500);
    // A fresh process must initialize both font clients again, including the
    // title atlas, rather than relying on another app having warmed fontsvc.
    if (!clickScanout(&q, terminal[0], terminal[1])) return false;
    if (!try waitLogN(log_path, "term: console up", 2, "Terminal did not reopen", spec, polls)) return false;
    if (!try waitLogN(log_path, "term: fonts frame=true grid=true", 2, "reopened Terminal title fell back to bitmap", spec, polls)) return false;
    sleepMs(250);
    _ = q.screendump(check_dir ++ "/terminal-reopened-title.ppm");
    if (!q.typeText("exit") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "dock: running terminal=false", 2, "reopened shell did not exit", spec, polls)) return false;
    const reopened_close = parseDot(readLog(log_path), "close=") orelse return false;
    if (!clickScanout(&q, reopened_close[0], reopened_close[1])) return false;
    if (!try waitLogN(log_path, "term: window closed", 2, "reopened terminal did not close", spec, polls)) return false;
    sleepMs(500);
    // With Settings still open, launch Files too (its pill sits below the
    // Settings window, so it stays clickable): a second app must open
    // alongside the first. This guards the session's memory budget — too
    // small a session quota refuses the second spawn (QuotaExceeded), which
    // read as "only one window at a time".
    const files = parseDockItem(readLog(log_path), 2) orelse {
        reportFailure(spec.name, "could not parse the dock's Files pill", log_path);
        return false;
    };
    const readies = countOccurrences(readLog(log_path), "gui: ready");
    if (!clickScanout(&q, files[0], files[1])) {
        reportFailure(spec.name, "QMP could not click the Files pill", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "dock: activate explorer", 1, "the Files pill did not reach the dock", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: ready", readies + 1, "the second app (Files) never opened alongside Settings", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: running explorer=true", 1, "Files launched but did not stay running beside Settings", spec, polls)) return false;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/files-after-terminal-exit.ppm");
    if (!try waitLogN(log_path, "topbar: active Files token=", 1, "Files menus did not become active", spec, polls)) return false;
    // New Folder's sheet at the session's 1.5x, for the screenshot:
    // Shift Cmd N opens it, Escape puts it away and makes nothing.
    {
        const sheets = countOccurrences(readLog(log_path), "gui: widget yes at");
        if (!q.chord2("shift", "meta_l", "n")) return sfail(spec, log_path, "press Shift Cmd N in Files");
        if (!try waitLogN(log_path, "gui: widget yes at", sheets + 1, "Shift Cmd N did not open New Folder in Files", spec, polls)) return false;
        sleepMs(400);
        _ = q.screendump(check_dir ++ "/files-new-15x.ppm");
        const actions = countOccurrences(readLog(log_path), "gui: action no");
        if (!q.sendKey("esc")) return false;
        if (!try waitLogN(log_path, "gui: action no", actions + 1, "Escape did not put New Folder away", spec, polls)) return false;
        sleepMs(300);
        _ = q.screendump(check_dir ++ "/files-15x.ppm");
    }
    if (!try openAppMenu(spec, log_path, polls, &q, "File", screenW(), screenH())) return false;
    if (!q.sendKey("ret")) return false; // Open the selected first folder.
    if (!try waitLogN(log_path, "gui: action files", 1, "File Open did not navigate Files", spec, polls)) return false;
    sleepMs(150);
    const bc_log = readLog(log_path);
    const bc_at = std.mem.lastIndexOf(u8, bc_log, "gui: breadcrumb location index=0 at ") orelse return sfail(spec, log_path, "missing root breadcrumb");
    const bc_x = parseAfter(bc_log[bc_at..], "at ") orelse return false;
    const bc_comma = std.mem.indexOfScalar(u8, bc_log[bc_at..], ',') orelse return false;
    const bc_y = parseAfter(bc_log[bc_at + bc_comma ..], ",") orelse return false;
    if (!clickScanout(&q, bc_x, bc_y)) return false;
    if (!try waitLogN(log_path, "gui: action location", 1, "root breadcrumb did not return to the capability root", spec, polls)) return false;
    sleepMs(150);
    if (!try openAppMenu(spec, log_path, polls, &q, "Go", screenW(), screenH())) return false;
    if (!q.sendKey("home") or !q.sendKey("down") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "gui: action refresh", 1, "Go Refresh did not refresh Files", spec, polls)) return false;
    sleepMs(150);
    const minimized = countOccurrences(readLog(log_path), "gui: minimized");
    if (!try openAppMenu(spec, log_path, polls, &q, "Window", screenW(), screenH())) return false;
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "gui: minimized", minimized + 1, "Window Minimize did not hide Files", spec, polls)) return false;
    const restored = countOccurrences(readLog(log_path), "gui: restored");
    if (!clickScanout(&q, files[0], files[1])) return false;
    if (!try waitLogN(log_path, "gui: restored", restored + 1, "dock did not restore menu-minimized Files", spec, polls)) return false;
    sleepMs(200);
    if (!try openAppMenu(spec, log_path, polls, &q, "Window", screenW(), screenH())) return false;
    if (!q.sendKey("end") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "dock: running explorer=false", 1, "Window Close did not close Files", spec, polls)) return false;

    // Reopen Files and activate real documents through the broker. Last two
    // root rows are the deliberately sorted zz fixtures; double-click is the
    // same activation path used by Enter and File > Open.
    // Its rows are clicked where the new Files says they are, once it is
    // in front: the line before is the closed one's, and a click before
    // the new window exists lands on whatever is under it (Settings,
    // 2026-12-13, under the gate's load: "double-click did not open the
    // first selected document").
    const reopen_lists = countOccurrences(readLog(log_path), "[explorer] gui: list files ");
    const reopen_fronts = countOccurrences(readLog(log_path), "topbar: active Files");
    if (!clickScanout(&q, files[0], files[1])) return false;
    if (!try waitLogN(log_path, "dock: running explorer=true", 2, "Files did not reopen", spec, polls)) return false;
    if (!try waitLogN(log_path, "[explorer] gui: list files ", reopen_lists + 1, "the reopened Files did not lay its list out", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: active Files", reopen_fronts + 1, "the reopened Files did not come to the front", spec, polls)) return false;
    sleepMs(300);
    const fg = parseListGeom(readLog(log_path), "files") orelse return sfail(spec, log_path, "Files handoff geometry");
    const fl = std.mem.lastIndexOf(u8, readLog(log_path), "gui: list files ") orelse return false;
    const count = parseAfter(readLog(log_path)[fl..], "count=") orelse return false;
    if (count < 2 or count > 9) return sfail(spec, log_path, "unexpected handoff fixture listing");
    const one_y = fg[1] + (count - 2) * fg[2] + fg[2] / 2;
    const two_y = one_y + fg[2];
    if (!clickScanout(&q, fg[0], one_y)) return false;
    sleepMs(80);
    if (!clickScanout(&q, fg[0], one_y)) return false;
    if (!try waitLogN(log_path, "editor: loaded zz-one.txt bytes=20", 1, "double-click did not open the first selected document", spec, polls)) return false;
    if (!q.chord("meta_l", "a") or !q.typeText("Changed first document") or !q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "editor: saved zz-one.txt", 1, "handed-off document could not save", spec, polls)) return false;
    // Restore Files in front, then open the other document into the same app.
    const files_fronts = countOccurrences(readLog(log_path), "topbar: active Files");
    if (!clickScanout(&q, files[0], files[1])) return false;
    sleepMs(250);
    // Files in front and the Editor behind it, each with a header (the
    // path, the tabs): the one behind wears the muted look. Photographed
    // for a person to look at, at the row's scale; nothing is counted.
    if (try waitLogN(log_path, "topbar: active Files", files_fronts + 1, "Files did not come back to the front", spec, polls)) {
        sleepMs(300);
        _ = q.screendump(check_dir ++ "/files-front-editor-behind.ppm");
    } else return false;
    if (!clickScanout(&q, fg[0], two_y)) return false;
    sleepMs(80);
    if (!clickScanout(&q, fg[0], two_y)) return false;
    if (!try waitLogN(log_path, "editor: loaded zz-two.txt bytes=21", 1, "second selected document did not open", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: tab 2/2 zz-two.txt", 1, "Files launched a second Editor instead of another tab", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/files-editor-tabs.ppm");
    // The dialog is its own process, so the broker keeps serving while one
    // is up: open the Editor's Open dialog, then hand a document over from
    // Files — the broker must queue it before the dialog is dismissed, and
    // the Editor must claim it once its call returns.
    const dialogs = countOccurrences(readLog(log_path), "chooser: open dialog");
    if (!q.chord("meta_l", "o")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", dialogs + 1, "Editor's Open dialog did not open on the desktop", spec, polls)) return false;
    sleepMs(200);
    const dialog = ChooserFrame.read(log_path) orelse return sfail(spec, log_path, "chooser frame geometry");
    const queued = countOccurrences(readLog(log_path), "filepicker: document queued");
    const claimed = countOccurrences(readLog(log_path), "filepicker: document handoff claimed");
    if (!clickScanout(&q, files[0], files[1])) return false;
    sleepMs(250);
    if (!clickScanout(&q, fg[0], one_y)) return false;
    sleepMs(80);
    if (!clickScanout(&q, fg[0], one_y)) return false;
    if (!try waitLogN(log_path, "filepicker: document queued", queued + 1, "broker did not queue a handoff while a dialog was open", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "filepicker: document handoff claimed") != claimed) return sfail(spec, log_path, "a blocked Editor claimed a handoff");
    // Focus the dialog by its title bar and cancel it; the Editor resumes
    // and claims the queued document.
    if (!clickScanout(&q, dialog[0] + dialog[2] / 2, dialog[1] + dialog[4] / 2)) return false;
    sleepMs(150);
    if (!q.sendKey("esc")) return false;
    if (!try waitLogN(log_path, "filepicker: document handoff claimed", claimed + 1, "Editor did not claim the handoff queued during its dialog", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: tab 3/3 zz-one.txt", 1, "claimed handoff did not open as a tab", spec, polls)) return false;
    // Close that clean duplicate tab so the steps below see the two tabs
    // they were written for.
    if (!q.chord("meta_l", "w")) return false;
    if (!try waitLogN(log_path, "editor: tab 2/2 zz-two.txt", 2, "duplicate handoff tab did not close", spec, polls)) return false;
    sleepMs(300);
    // A picture goes to Pictures, by another broker: the viewer is handed
    // that one file and shows it. Its row sorts just before the two
    // documents'.
    if (!clickScanout(&q, files[0], files[1])) return false;
    sleepMs(250);
    const pic_y = one_y - fg[2];
    if (!clickScanout(&q, fg[0], pic_y)) return false;
    sleepMs(80);
    if (!clickScanout(&q, fg[0], pic_y)) return false;
    if (!try waitLogN(log_path, "pictures: showing zy-pic.png 6x4 PNG", 1, "the viewer did not decode the picture it was handed", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: image at ", 1, "the viewer never drew the picture", spec, polls)) return false;
    sleepMs(700);
    {
        const content = readLog(log_path);
        const at = std.mem.lastIndexOf(u8, content, "gui: image at ").?;
        const line = content[at..@min(content.len, at + 96)];
        const ix = parseAfter(line, "at ") orelse return sfail(spec, log_path, "parse the picture's place");
        const iy = parseAfter(line, ",") orelse return sfail(spec, log_path, "parse the picture's place");
        const iw = parseAfter(line, "size ") orelse return sfail(spec, log_path, "parse the picture's size");
        const ih = parseAfter(line, "x") orelse return sfail(spec, log_path, "parse the picture's size");
        _ = q.screendump(check_dir ++ "/pictures.ppm");
        const shot = readPpm(check_dir ++ "/pictures.ppm") orelse return sfail(spec, log_path, "read the Pictures screendump");
        // Shown whole and never enlarged, it is 6 by 4 in the middle of
        // its leaf: the pixel there is the picture's (200 of blue), and
        // the leaf's corner is the window's ground.
        const mid = pixelAt(shot, ix + iw / 2, iy + ih / 2);
        const corner = pixelAt(shot, ix + 4, iy + 4);
        if (mid[2] < 190 or mid[2] > 210 or (corner[0] == mid[0] and corner[1] == mid[1] and corner[2] == mid[2])) return sfail(spec, log_path, "the picture's pixels are not on the screen");
    }
    if (!try openAppMenu(spec, log_path, polls, &q, "Window", screenW(), screenH())) return false;
    if (!q.sendKey("end") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "pictures: closed", 1, "Pictures did not close", spec, polls)) return false;
    sleepMs(500);
    // The selected view belongs to the document now; closing Files must not
    // revoke it or leave the editor dependent on the sender process.
    // Files is brought to the front if it is not there: with Pictures
    // gone it usually is, and a click on the pill of the window in
    // front puts it away.
    if (!activeIs(readLog(log_path), "Files")) {
        if (!clickScanout(&q, files[0], files[1])) return false;
    }
    {
        var waited: u32 = 0;
        while (!activeIs(readLog(log_path), "Files")) : (waited += poll_ms) {
            if (waited > 15_000) return sfail(spec, log_path, "bring Files to the front");
            sleepMs(poll_ms);
        }
    }
    sleepMs(200);
    if (!try openAppMenu(spec, log_path, polls, &q, "Window", screenW(), screenH())) return false;
    if (!q.sendKey("end") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "dock: running explorer=false", 2, "Files did not close after handoff", spec, polls)) return false;
    if (!q.chord2("shift", "ctrl", "tab") or !q.chord("meta_l", "a") or !q.typeText("Saved after Files exit") or !q.chord("meta_l", "s")) return false;
    if (!try waitLogN(log_path, "editor: saved zz-one.txt", 2, "Files exit invalidated the document's save authority", spec, polls)) return false;
    if (!q.chord2("shift", "meta_l", "w")) return false;
    if (!try waitLogN(log_path, "editor: exit", 1, "clean handed-off tabs did not close", spec, polls)) return false;
    // Opening the first file again proves the save used the handed-off view.
    // The 22-byte load was already logged once (the claimed handoff's tab),
    // so wait for the next one, not the first: waiting for the first let
    // the close chord below go out before the reopened Editor existed
    // whenever the relaunch was slow (a load-dependent flake, 2026-10-08).
    const loaded_before = countOccurrences(readLog(log_path), "editor: loaded zz-one.txt bytes=22");
    const lists_before = countOccurrences(readLog(log_path), "gui: list files ");
    const fronts_before = countOccurrences(readLog(log_path), "topbar: active Files");
    if (!clickScanout(&q, files[0], files[1])) return false;
    if (!try waitLogN(log_path, "dock: running explorer=true", 3, "Files did not relaunch for persistence check", spec, polls)) return false;
    // Its list laid out and its window in front before the row is
    // double-clicked: 200 ms after the dock said it was running was
    // neither, with the gate's other drills going, and the drill sat
    // out its time on a click that reached nothing (2026-12-10).
    if (!try waitLogN(log_path, "gui: list files ", lists_before + 1, "the relaunched Files did not lay its list out", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: active Files", fronts_before + 1, "the relaunched Files did not come to the front", spec, polls)) return false;
    sleepMs(300);
    if (!clickScanout(&q, fg[0], one_y)) return false;
    sleepMs(80);
    if (!clickScanout(&q, fg[0], one_y)) return false;
    if (!try waitLogN(log_path, "editor: loaded zz-one.txt bytes=22", loaded_before + 1, "handoff save did not persist across Editor restart", spec, polls)) return false;
    sleepMs(200); // the reopened Editor's window takes the focus a beat after it loads
    if (!q.chord2("shift", "meta_l", "w")) return false;
    if (!try waitLogN(log_path, "editor: exit", 2, "reopened Editor did not close", spec, polls)) return false;

    // A resident dock must ignore Escape even when directly focused.
    if (!clickScanout(&q, 5, screenH() - 24) or !q.sendKey("esc")) return false;
    sleepMs(150);
    if (countOccurrences(readLog(log_path), "dock: closed") != 0) return sfail(spec, log_path, "Escape dismissed resident dock");
    if (!q.chord("meta_l", "spc")) return false;
    if (!try waitLogN(log_path, launcher_ready_line, 1, "global app launcher did not open", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/launcher.ppm");
    if (!q.typeText("zzzz")) return false;
    sleepMs(120);
    _ = q.screendump(check_dir ++ "/launcher-empty.ppm");
    if (!q.chord("meta_l", "a") or !q.typeText("create tabs")) return false;
    // Cut into the session clipboard, replace the query, then paste it back.
    // Activation below must still select Editor by its description; a broken
    // clipboard path would leave the deliberately unmatched replacement.
    if (!q.chord("meta_l", "a") or !q.chord("meta_l", "x") or !q.typeText("zzzz")) return false;
    if (!q.chord("meta_l", "a") or !q.chord("meta_l", "v")) return false;
    sleepMs(120);
    _ = q.screendump(check_dir ++ "/launcher-search.ppm");
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "launcher: activate medit", 1, "description search did not launch Editor", spec, polls)) return false;
    if (!try waitLogN(log_path, "editor: ready", 3, "launcher did not start Editor", spec, polls)) return false;
    // Repeated invocation restores the existing app; Escape restores input.
    if (!q.chord("meta_l", "spc")) return false;
    if (!try waitLogN(log_path, launcher_ready_line, 2, "launcher did not reopen", spec, polls)) return false;
    if (!q.typeText("editor") or !q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "launcher: activate medit", 2, "launcher did not restore Editor", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "editor: ready") != 3) return sfail(spec, log_path, "launcher duplicated running Editor");
    if (!q.chord("meta_l", "spc")) return false;
    if (!try waitLogN(log_path, launcher_ready_line, 3, "launcher could not reopen for menu shortcut", spec, polls)) return false;
    const launcher_popups = countOccurrences(readLog(log_path), "topbar: popup at");
    if (!q.sendKey("f10")) return false;
    if (!try waitLogN(log_path, "launcher: dismissed", 3, "F10 did not dismiss launcher", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: popup at", launcher_popups + 1, "F10 in launcher did not open the system menu", spec, polls)) return false;
    if (!q.sendKey("esc")) return false;
    // A real Editor command proves the nested launcher/menu transition
    // restored the application, rather than leaving focus on resident chrome.
    const launcher_pickers = countOccurrences(readLog(log_path), "chooser: open dialog");
    if (!q.chord("meta_l", "o")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", launcher_pickers + 1, "Escape after launcher F10 lost Editor focus", spec, polls)) return false;
    if (!q.sendKey("esc")) return false;
    sleepMs(150);
    if (!q.chord("meta_l", "spc")) return false;
    if (!try waitLogN(log_path, launcher_ready_line, 4, "launcher could not be dismissed", spec, polls)) return false;
    if (!q.sendKey("esc")) return false;
    if (!try waitLogN(log_path, "launcher: dismissed", 4, "Escape did not dismiss launcher", spec, polls)) return false;
    if (!q.chord2("shift", "meta_l", "w")) return false;
    if (!try waitLogN(log_path, "editor: exit", 3, "launcher dismissal lost Editor focus", spec, polls)) return false;

    // The Network tab, as an administrator: select the one interface, switch
    // it to Static (the fields seed with its live address), Apply — the
    // service reconfigures live and the settings are saved for the boot.
    // Settings is still up from the scale round trip; the launcher brings
    // its window back rather than starting another.
    const activates = countOccurrences(readLog(log_path), "launcher: activate settings");
    const actives = countOccurrences(readLog(log_path), "topbar: active Settings");
    if (!q.chord("meta_l", "spc")) return false;
    if (!try waitLogN(log_path, launcher_ready_line, 5, "launcher did not open for the network step", spec, polls)) return false;
    if (!q.typeText("settings") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Settings for the network step");
    if (!try waitLogN(log_path, "launcher: activate settings", activates + 1, "the launcher did not activate Settings", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: active Settings", actives + 1, "Settings did not come to the front for the network step", spec, polls)) return false;
    // The launcher brings the Settings window already open to the front —
    // the same window, so no new tab line is logged: an absolute wait on
    // the one it logged when it opened is the right one here.
    if (!try waitLogN(log_path, "gui: tab tabs 2 at", 1, "the Network tab was not logged", spec, polls)) return false;
    sleepMs(500);
    const net_tab = tabCenter(readLog(log_path), "tabs", 2) orelse return sfail(spec, log_path, "find the Network tab");
    if (!clickScanout(&q, net_tab[0], net_tab[1])) return sfail(spec, log_path, "click the Network tab");
    const ifaces = waitListGeom(spec, log_path, polls, "ifaces") orelse return sfail(spec, log_path, "the interface list was not laid out");
    if (!try waitLogN(log_path, "netsvc: net1 dhcp bound", 1, "the second NIC never leased", spec, polls)) return false;
    if (listCount(readLog(log_path), "ifaces") != 2) return sfail(spec, log_path, "the interface list did not show both NICs");
    if (!clickScanout(&q, ifaces[0], ifaces[1] + ifaces[2] / 2)) return sfail(spec, log_path, "select the interface");
    if (!try waitLogN(log_path, "gui: tab netmode 1 at", 1, "the mode switch never appeared", spec, polls)) return false;
    sleepMs(300);
    const static_tab = tabCenter(readLog(log_path), "netmode", 1) orelse return sfail(spec, log_path, "find the Static switch");
    // Selecting the interface already showed Apply (and, when the interface
    // is static already, its fields), so no new announce follows this click;
    // what it does cause is the runtime's action line for the switch.
    const mode_actions = countOccurrences(readLog(log_path), "gui: action netmode");
    if (!clickScanout(&q, static_tab[0], static_tab[1])) return sfail(spec, log_path, "switch to Static");
    if (!try waitLogN(log_path, "gui: action netmode", mode_actions + 1, "the Static switch did not fire", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: widget netapply at", 1, "the Apply button never appeared", spec, polls)) return false;
    sleepMs(300);
    const apply_net = widgetCenter(readLog(log_path), "netapply") orelse return sfail(spec, log_path, "find Apply");
    // The cluster unit boots net0 static at this address already; Apply
    // reconfigures it with the seeded fields, so the service says it again.
    const statics = countOccurrences(readLog(log_path), "netsvc: net0 static 10.77.0.1/24");
    if (!clickScanout(&q, apply_net[0], apply_net[1])) return sfail(spec, log_path, "click Apply");
    if (!try waitLogN(log_path, "netsvc: net0 static 10.77.0.1/24", statics + 1, "the service did not take the static configuration", spec, polls)) return false;
    if (!try waitLogN(log_path, "sysconf: saved net", 1, "the network settings were not saved", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/settings-network.ppm");
    const closed_before = countOccurrences(readLog(log_path), "gui: closed");
    if (!q.chord("meta_l", "w")) return false;
    if (!try waitLogN(log_path, "gui: closed", closed_before + 1, "Settings did not close after the network step", spec, polls)) return false;

    // Logs: an administrator's session reads the machine's log, and is
    // handed the kept log (this boot, the disk's first, is all it has).
    // A line selected is copied.
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher for Logs");
    if (!try waitLogN(log_path, launcher_ready_line, 6, "the launcher did not open for Logs", spec, polls)) return false;
    if (!q.typeText("logs") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Logs");
    if (!try waitLogN(log_path, "console: up total=", 1, "Logs never read the log for alice", spec, polls)) return false;
    if (!try waitLogN(log_path, "console: kept boots=1", 1, "Logs was not handed the kept log for alice", spec, polls)) return false;
    const log_lines = waitListGeom(spec, log_path, polls, "lines") orelse return false;
    sleepMs(800);
    _ = q.screendump(check_dir ++ "/console-alice.ppm");
    if (!clickScanout(&q, log_lines[0], log_lines[1] + log_lines[2] / 2)) return sfail(spec, log_path, "select a line in Logs");
    // Copy line is there once the selected line is read: wait for it.
    var copy_wait: u32 = 0;
    while (widgetCenter(readLog(log_path), "copy-line") == null and copy_wait < 30_000) : (copy_wait += poll_ms) sleepMs(poll_ms);
    sleepMs(300);
    const copy_line = widgetCenter(readLog(log_path), "copy-line") orelse return sfail(spec, log_path, "find Copy line");
    if (!clickScanout(&q, copy_line[0], copy_line[1])) return sfail(spec, log_path, "click Copy line");
    if (!try waitLogN(log_path, "console: copied 1 line", 1, "Copy line did not copy the selected line", spec, polls)) return false;
    const closed_before_console = countOccurrences(readLog(log_path), "gui: closed");
    const six_before_logs = countOccurrences(readLog(log_path), "dock: ready n=6");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Logs");
    if (!try waitLogN(log_path, "gui: closed", closed_before_console + 1, "Logs did not close", spec, polls)) return false;
    // Logs had a pill of its own while it ran; the next step counts on
    // the dock having taken it away again.
    if (!try waitLogN(log_path, "dock: ready n=6", six_before_logs + 1, "the dock did not take Logs' pill away", spec, polls)) return false;

    // An app that is not on the dock gets a pill while it runs: Activity
    // from the launcher adds a seventh pill, which toggles its window like
    // any other, and the pill goes when the app closes (2026-09-24).
    const activity_before = countOccurrences(readLog(log_path), "activity: machine cores=");
    // The dock announces its pills again when one comes or goes; wait for
    // the announce this launch causes, not the first seven-pill one in the
    // log (an earlier step's), or the click below aims at a stale pill.
    const seven_before = countOccurrences(readLog(log_path), "dock: ready n=7");
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher for Activity");
    if (!try waitLogN(log_path, launcher_ready_line, 7, "the launcher did not open for Activity", spec, polls)) return false;
    if (!q.typeText("activity") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Activity");
    if (!try waitLogN(log_path, "activity: machine cores=", activity_before + 1, "Activity never came up for alice", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: ready n=7", seven_before + 1, "the dock did not add a pill for the running Activity", spec, polls)) return false;
    sleepMs(500);
    const act_pill = parseDockItem(readLog(log_path), 6) orelse return sfail(spec, log_path, "parse the Activity pill");
    const min_before = countOccurrences(readLog(log_path), "gui: minimized");
    if (!clickScanout(&q, act_pill[0], act_pill[1])) return sfail(spec, log_path, "click the Activity pill to hide");
    if (!try waitLogN(log_path, "gui: minimized", min_before + 1, "the Activity pill did not hide its window", spec, polls)) return false;
    sleepMs(500);
    const rest_before = countOccurrences(readLog(log_path), "gui: restored");
    if (!clickScanout(&q, act_pill[0], act_pill[1])) return sfail(spec, log_path, "click the Activity pill to bring it back");
    if (!try waitLogN(log_path, "gui: restored", rest_before + 1, "the Activity pill did not bring its window back", spec, polls)) return false;
    sleepMs(300);
    const closed_before_activity = countOccurrences(readLog(log_path), "gui: closed");
    const six_before = countOccurrences(readLog(log_path), "dock: ready n=6");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Activity");
    if (!try waitLogN(log_path, "gui: closed", closed_before_activity + 1, "Activity did not close", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: ready n=6", six_before + 1, "the dock kept Activity's pill after it closed", spec, polls)) return false;

    // The clock is pressed for the month. Calendar opens with today
    // marked; the next month has no today, and "This month" brings it
    // back. It holds the locale service and the display, and nothing
    // else.
    const clock = topbarButton(readLog(log_path), "clock") orelse return sfail(spec, log_path, "the bar logged no clock to press");
    if (!clickScanout(&q, clock[0], clock[1])) return sfail(spec, log_path, "press the clock");
    if (!try waitLogN(log_path, "topbar: pressed clock", 1, "the bar did not take the press on its clock", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: widget today at", 1, "Calendar did not open on a month with today in it", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: active Calendar", 1, "Calendar did not come to the front", spec, polls)) return false;
    sleepMs(400);
    _ = q.screendump(check_dir ++ "/calendar.ppm");
    const next = widgetCenter(readLog(log_path), "next") orelse return sfail(spec, log_path, "no next-month button was logged");
    const widgets_before = countOccurrences(readLog(log_path), "gui: widget this at");
    if (!clickScanout(&q, next[0], next[1])) return sfail(spec, log_path, "click next month");
    // The set of widgets changed (no today), so it is announced again.
    if (!try waitLogN(log_path, "gui: widget this at", widgets_before + 1, "the next month was not laid out", spec, polls)) return false;
    sleepMs(300);
    const this = widgetCenter(readLog(log_path), "this") orelse return sfail(spec, log_path, "no This month button was logged");
    const todays = countOccurrences(readLog(log_path), "gui: widget today at");
    if (!clickScanout(&q, this[0], this[1])) return sfail(spec, log_path, "click This month");
    if (!try waitLogN(log_path, "gui: widget today at", todays + 1, "This month did not bring today back", spec, polls)) return false;
    const closed_before_cal = countOccurrences(readLog(log_path), "gui: closed");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Calendar");
    if (!try waitLogN(log_path, "gui: closed", closed_before_cal + 1, "Calendar did not close", spec, polls)) return false;

    // Software Update in an administrator's session: it is handed the
    // system volume's staging folder and nothing of the home, where a
    // system image does not fit (8 MB; found on the Pi, 2026-12-10, the
    // drill of the window having run it outside a session). A check
    // gets as far as asking the server, of which this machine has none
    // that answers: what matters is that there was somewhere to write.
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher for Software Update");
    if (!try waitLogN(log_path, launcher_ready_line, 8, "the launcher did not open for Software Update", spec, polls)) return false;
    if (!q.typeText("software") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Software Update");
    if (!try waitLogN(log_path, "gui: widget check at", 1, "Software Update never came up for alice", spec, polls)) return false;
    sleepMs(400);
    const field = widgetCenter(readLog(log_path), "server-0") orelse return sfail(spec, log_path, "no server field was logged");
    if (!clickScanout(&q, field[0], field[1])) return sfail(spec, log_path, "click the server field");
    sleepMs(200);
    if (!q.typeText("http://10.0.2.2:9") or !q.sendKey("ret")) return sfail(spec, log_path, "type a server");
    if (!try waitLogN(log_path, "softupdate: server saved", 1, "the server was not saved in a session", spec, polls)) return false;
    sleepMs(400);
    const check = widgetCenter(readLog(log_path), "check") orelse return sfail(spec, log_path, "no Check button was logged");
    if (!clickScanout(&q, check[0], check[1])) return sfail(spec, log_path, "click Check for updates");
    if (!try waitLogN(log_path, "softupdate: staging ", 1, "an administrator's Software Update had nowhere to keep an update", spec, polls)) return false;
    if (!try waitLogN(log_path, "softupdate: not checked:", 1, "the check did not come back", spec, polls)) return false;
    const closed_before_update = countOccurrences(readLog(log_path), "gui: closed");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Software Update");
    if (!try waitLogN(log_path, "gui: closed", closed_before_update + 1, "Software Update did not close", spec, polls)) return false;

    // Users, in an administrator's session: the two accounts the
    // system came with are listed; a third is added with a limit on
    // its home, made an administrator, and removed, which takes two
    // presses. Each is a request the session manager logs.
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher for Users");
    if (!try waitLogN(log_path, launcher_ready_line, 9, "the launcher did not open for Users", spec, polls)) return false;
    if (!q.typeText("users") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Users");
    _ = waitListGeom(spec, log_path, polls, "users") orelse return sfail(spec, log_path, "the list of users was not laid out");
    if (listCount(readLog(log_path), "users") != 2) return sfail(spec, log_path, "Users did not list the machine's two accounts");
    if (!try waitLogN(log_path, "topbar: active Users", 1, "Users did not come to the front", spec, polls)) return false;
    sleepMs(400);
    const add_tab = tabCenter(readLog(log_path), "tabs", 1) orelse return sfail(spec, log_path, "find the Add a user tab");
    if (!clickScanout(&q, add_tab[0], add_tab[1])) return sfail(spec, log_path, "click the Add a user tab");
    if (!try waitLogN(log_path, "gui: widget add at", 1, "the Add a user page was not laid out", spec, polls)) return false;
    sleepMs(300);
    for ([_][2][]const u8{ .{ "name-0", "dana" }, .{ "pass-0", "dana-pass" }, .{ "again-0", "dana-pass" }, .{ "disk-0", "16mb" } }) |f| {
        const at = widgetCenter(readLog(log_path), f[0]) orelse return sfail(spec, log_path, "a field of the new user's was not logged");
        if (!clickScanout(&q, at[0], at[1])) return sfail(spec, log_path, "click a field of the new user's");
        sleepMs(200);
        if (!q.typeText(f[1])) return sfail(spec, log_path, "type into a field of the new user's");
        sleepMs(150);
    }
    const add = widgetCenter(readLog(log_path), "add") orelse return sfail(spec, log_path, "no Add user button was logged");
    if (!clickScanout(&q, add[0], add[1])) return sfail(spec, log_path, "click Add user");
    // Making the account takes seconds on a board (the passphrase is
    // stretched): the page says so first, its fields and button
    // disabled, and says the outcome in place.
    const users_says = "[users] users: the form says: ";
    if (!try waitLogN(log_path, users_says ++ "Creating the account…", 1, "Users did not say it was making the account", spec, polls)) return false;
    if (!try waitLogN(log_path, "usersvc: a new user: dana", 1, "the new user was not made", spec, polls)) return false;
    if (!try waitLogN(log_path, users_says ++ "dana can sign in now.", 1, "Users did not say the account was made", spec, polls)) return false;
    if (!try waitLogN(log_path, "usersvc: dana's home may grow to 16 MB", 1, "the new user's limit was not kept", spec, polls)) return false;
    // She is selected, so her panel is there: its toggle and its button.
    if (!try waitLogN(log_path, "gui: widget remove at", 1, "the new user's panel was not shown", spec, polls)) return false;
    sleepMs(400);
    if (listCount(readLog(log_path), "users") != 3) return sfail(spec, log_path, "the list did not gain the new user");
    _ = q.screendump(check_dir ++ "/users.ppm");
    const admin_t = widgetCenter(readLog(log_path), "admin") orelse return sfail(spec, log_path, "no Administrator toggle was logged");
    if (!clickScanout(&q, admin_t[0], admin_t[1])) return sfail(spec, log_path, "click the Administrator toggle");
    if (!try waitLogN(log_path, "usersvc: dana is now an administrator", 1, "the new user was not made an administrator", spec, polls)) return false;
    sleepMs(500);
    for (0..2) |press| {
        const rm = widgetCenter(readLog(log_path), "remove") orelse return sfail(spec, log_path, "no Remove button was logged");
        if (!clickScanout(&q, rm[0], rm[1])) return sfail(spec, log_path, "click Remove");
        sleepMs(600);
        if (press == 0 and countOccurrences(readLog(log_path), "usersvc: removed") != 0) return sfail(spec, log_path, "a user was removed at the first press");
    }
    if (!try waitLogN(log_path, "usersvc: removed, with their home: dana", 1, "the user was not removed at the second press", spec, polls)) return false;
    // Her own passphrase. A wrong one first: the page says "Changing the
    // passphrase…" with its fields and button disabled while the session
    // manager checks (a refusal comes after two seconds' pause); three
    // keys typed meanwhile are dropped when it is over; the refusal is
    // said in place, and the three passphrase fields are new and empty.
    // Then the right one, typed into those fields alone, changes it,
    // which it could not if the dropped keys or the wrong passphrase were
    // still in them; and back, so the volume is as it was.
    {
        const pass_tab = tabCenter(readLog(log_path), "tabs", 2) orelse return sfail(spec, log_path, "find the Your passphrase tab");
        if (!clickScanout(&q, pass_tab[0], pass_tab[1])) return sfail(spec, log_path, "click the Your passphrase tab");
        if (!try waitLogN(log_path, "[users] gui: widget passwd at", 1, "the Your passphrase page was not laid out", spec, polls)) return false;
        sleepMs(300);
        const tries = comptime [_]struct { old: []const u8, new: []const u8, says: []const u8 }{
            .{ .old = "not-alice-pass", .new = "alice-new", .says = "That is not the passphrase you have." },
            .{ .old = "alice-pass", .new = "alice-new", .says = "Your passphrase is changed. Your files are as they were." },
            .{ .old = "alice-new", .new = "alice-pass", .says = "Your passphrase is changed. Your files are as they were." },
        };
        var ids_before: [3][16]u8 = @splat(@splat(0));
        inline for (tries, 0..) |t, ti| {
            var ids: [3][16]u8 = @splat(@splat(0));
            for ([_][]const u8{ "old-", "new-", "new2-" }, [_][]const u8{ t.old, t.new, t.new }, 0..) |prefix, text, fi| {
                const id = lastWidgetId(readLog(log_path), "[users] gui: widget ", prefix, &ids[fi]) orelse return sfail(spec, log_path, "a passphrase field was not logged");
                if (ti > 0 and std.mem.eql(u8, id, std.mem.sliceTo(&ids_before[fi], 0))) return sfail(spec, log_path, "the passphrase fields were not renewed (emptied) after a change was answered");
                const at = widgetCenter(readLog(log_path), id) orelse return sfail(spec, log_path, "a passphrase field had no place");
                if (!clickScanout(&q, at[0], at[1])) return sfail(spec, log_path, "click a passphrase field");
                sleepMs(200);
                if (!q.typeText(text)) return sfail(spec, log_path, "type into a passphrase field");
                sleepMs(150);
            }
            ids_before = ids;
            const submits_before = countOccurrences(readLog(log_path), "[users] gui: action passwd");
            const agains_before = countOccurrences(readLog(log_path), "[users] gui: action again");
            const pw = widgetCenter(readLog(log_path), "passwd") orelse return sfail(spec, log_path, "no Change passphrase button was logged");
            if (!clickScanout(&q, pw[0], pw[1])) return sfail(spec, log_path, "click Change passphrase");
            if (!try waitLogN(log_path, users_says ++ "Changing the passphrase…", ti + 1, "Users did not say it was changing the passphrase", spec, polls)) return false;
            if (ti == 0) {
                if (!q.typeText("zzz")) return sfail(spec, log_path, "type during the passphrase check");
                // Said once the frame its update made (the busy page) is
                // committed: the picture is that state.
                if (!try waitLogN(log_path, "[users] gui: action passwd", submits_before + 1, "the busy page was never drawn", spec, polls)) return false;
                if (countOccurrences(readLog(log_path), users_says ++ t.says) == 0) _ = q.screendump(check_dir ++ "/users-changing.ppm");
            }
            if (!try waitLogN(log_path, users_says ++ t.says, if (ti == 2) 2 else 1, "Users did not say how the passphrase change went, in place", spec, polls)) return false;
            if (ti == 0) {
                if (!try waitLogN(log_path, "[users] gui: busy over; dropped 3 keys", 1, "the keys typed during the passphrase check were not dropped", spec, polls)) return false;
                if (countOccurrences(readLog(log_path), "usersvc: passphrase changed") != 0) return sfail(spec, log_path, "a wrong passphrase changed it");
            } else {
                if (!try waitLogN(log_path, "usersvc: passphrase changed for alice", ti, "the right passphrase did not change it (were the fields emptied after the refusal?)", spec, polls)) return false;
            }
            if (!try waitLogN(log_path, "[users] gui: action again", agains_before + 1, "the page was not drawn again with the outcome", spec, polls)) return false;
            sleepMs(300);
        }
    }
    const closed_before_users = countOccurrences(readLog(log_path), "gui: closed");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Users");
    if (!try waitLogN(log_path, "gui: closed", closed_before_users + 1, "Users did not close", spec, polls)) return false;

    // Calculator: sums a binary fraction gets wrong, pressed on its
    // keys. 0.1 + 0.2 is 0.3. A third is written with its repeat
    // marked, and an operator after = goes on from it as `ans`, its
    // exact value: times 3 it is 1, which the digits it was shown with
    // would not be. A function
    // key writes its sign: √2 × √2 is 2, not 2.0000000000000004. π is
    // cut, never rounded, and the screenshot is taken with it showing
    // and five sums in the history.
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher for Calculator");
    if (!try waitLogN(log_path, launcher_ready_line, 10, "the launcher did not open for Calculator", spec, polls)) return false;
    if (!q.typeText("calculator") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Calculator");
    if (!try waitLogN(log_path, "gui: widget equals at", 1, "Calculator never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: active Calculator", 1, "Calculator did not come to the front", spec, polls)) return false;
    sleepMs(400);
    const sums = [_]struct { keys: []const []const u8, says: []const u8 }{
        .{ .keys = &.{ "k:0", "k:.", "k:1", "k:+", "k:0", "k:.", "k:2", "equals" }, .says = "calculator: 0.1+0.2 = 0.3" },
        .{ .keys = &.{ "clear", "k:1", "k:\u{00f7}", "k:3", "equals" }, .says = "calculator: 1\u{00f7}3 = 0.(3)" },
        .{ .keys = &.{ "k:\u{00d7}", "k:3", "equals" }, .says = "calculator: ans\u{00d7}3 = 1" },
        .{ .keys = &.{ "clear", "k:1", "k:\u{00f7}", "k:0", "equals" }, .says = "calculator: 1\u{00f7}0: divide_by_zero" },
        .{ .keys = &.{ "clear", "k:\u{221a}", "k:2", "k:\u{00d7}", "k:\u{221a}", "k:2", "equals" }, .says = "calculator: \u{221a}2\u{00d7}\u{221a}2 = 2" },
        .{ .keys = &.{ "k:\u{03c0}", "equals" }, .says = "calculator: \u{03c0} = 3.14159265358979323846264338327\u{2026}" },
    };
    for (sums, 0..) |sum, si| {
        for (sum.keys) |k| {
            const actions = countOccurrences(readLog(log_path), "gui: action ");
            const at = widgetCenter(readLog(log_path), k) orelse return sfail(spec, log_path, "a key of the calculator's was not logged");
            if (!clickScanout(&q, at[0], at[1])) return sfail(spec, log_path, "press a key of the calculator's");
            if (!try waitLogN(log_path, "gui: action ", actions + 1, "a key of the calculator's did nothing", spec, polls)) return false;
            sleepMs(120);
        }
        if (!try waitLogN(log_path, sum.says, 1, "the calculator did not work a sum out as it should", spec, polls)) return false;
        if (si == sums.len - 1) {
            if (!try waitLogN(log_path, "gui: list history ", 1, "the calculator's history was not logged", spec, polls)) return false;
            sleepMs(300);
            _ = q.screendump(check_dir ++ "/calculator.ppm");
        }
    }
    // A sum from the history, newest first: π, √2×√2, ans×3, 1÷3,
    // 0.1+0.2. The fourth row's answer comes back as `ans`, and an
    // operator goes on from its exact value: a third times 3 is 1.
    {
        const content = readLog(log_path);
        if (listCount(content, "history") != 5) return sfail(spec, log_path, "the calculator's history did not hold five sums");
        const g = parseListGeom(content, "history") orelse return sfail(spec, log_path, "the calculator's history was logged short");
        if (!clickScanout(&q, g[0], g[1] + 3 * g[2] + g[2] / 2)) return sfail(spec, log_path, "press a row of the calculator's history");
        if (!try waitLogN(log_path, "calculator: back to 1\u{00f7}3 = 0.(3)", 1, "a row of the calculator's history did not bring its answer back", spec, polls)) return false;
        sleepMs(200);
        for ([_][]const u8{ "k:\u{00d7}", "k:3", "equals" }) |k| {
            const actions = countOccurrences(readLog(log_path), "gui: action ");
            const at = widgetCenter(readLog(log_path), k) orelse return sfail(spec, log_path, "a key of the calculator's was not logged");
            if (!clickScanout(&q, at[0], at[1])) return sfail(spec, log_path, "press a key of the calculator's");
            if (!try waitLogN(log_path, "gui: action ", actions + 1, "a key of the calculator's did nothing", spec, polls)) return false;
            sleepMs(120);
        }
        if (!try waitLogN(log_path, "calculator: ans\u{00d7}3 = 1", 2, "an answer from the history did not go on from its exact value", spec, polls)) return false;
    }
    // Made as large as the screen, the keys grow into the room (the
    // grid grows and every key fills its cell) and the history takes
    // the height beside them: nothing is left in a corner.
    {
        const maxed_before = countOccurrences(readLog(log_path), "gui: maximized");
        const max_dot = parseDot(readLog(log_path), "max=") orelse return sfail(spec, log_path, "find the calculator's maximize dot");
        const eq_before = widgetCenter(readLog(log_path), "equals") orelse return sfail(spec, log_path, "the calculator's = was not logged");
        if (!clickScanout(&q, max_dot[0], max_dot[1])) return sfail(spec, log_path, "click the calculator's maximize dot");
        if (!try waitLogN(log_path, "gui: maximized", maxed_before + 1, "the calculator did not maximize", spec, polls)) return false;
        sleepMs(800);
        _ = q.screendump(check_dir ++ "/calculator-max.ppm");
        const eq_after = widgetCenter(readLog(log_path), "equals") orelse return sfail(spec, log_path, "find = in the larger calculator");
        if (eq_after[1] <= eq_before[1] + 50) return sfail(spec, log_path, "the larger calculator left its keys where the smaller one had them");
    }
    // The field keeps the keyboard: Clear and a key are clicked, and
    // the rest is typed with no click on the field. After = an
    // operator typed goes on from the answer (`ans*2`), and a third
    // carried that way times 3 is 1. A root typed is worked out
    // exactly: √8/√2 is 2, where a calculator that rounds says
    // 2.0000000000000004. Escape clears the sum and keeps `ans`.
    {
        for ([_][]const u8{ "clear", "k:7" }) |k| {
            const actions = countOccurrences(readLog(log_path), "gui: action ");
            const at = widgetCenter(readLog(log_path), k) orelse return sfail(spec, log_path, "a key of the calculator's was not logged");
            if (!clickScanout(&q, at[0], at[1])) return sfail(spec, log_path, "press a key of the calculator's");
            if (!try waitLogN(log_path, "gui: action ", actions + 1, "a key of the calculator's did nothing", spec, polls)) return false;
            sleepMs(150);
        }
        const typed = [_]struct { keys: []const u8, says: []const u8 }{
            .{ .keys = "+5", .says = "calculator: 7+5 = 12" },
            .{ .keys = "*2", .says = "calculator: ans*2 = 24" },
            .{ .keys = "1/3", .says = "calculator: 1/3 = 0.(3)" },
            .{ .keys = "*3", .says = "calculator: ans*3 = 1" },
            .{ .keys = "sqrt(8)/sqrt(2)", .says = "calculator: sqrt(8)/sqrt(2) = 2" },
        };
        for (typed, 0..) |t, ti| {
            if (!q.typeText(t.keys) or !q.sendKey("ret")) return sfail(spec, log_path, "type a sum into the calculator");
            if (!try waitLogN(log_path, t.says, 1, "a sum typed after a click on a key was not worked out as it should be", spec, polls)) return false;
            if (ti == 1) {
                sleepMs(400);
                _ = q.screendump(check_dir ++ "/calculator-chain.ppm");
            }
            sleepMs(150);
        }
        if (!q.typeText("9") or !q.sendKey("esc")) return sfail(spec, log_path, "type and clear in the calculator");
        sleepMs(300);
        if (!q.typeText("ans+1") or !q.sendKey("ret")) return sfail(spec, log_path, "type ans into the calculator");
        if (!try waitLogN(log_path, "calculator: ans+1 = 3", 1, "Escape did not clear the sum, or did not keep ans", spec, polls)) return false;
    }
    const closed_before_calc = countOccurrences(readLog(log_path), "gui: closed");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Calculator");
    if (!try waitLogN(log_path, "gui: closed", closed_before_calc + 1, "Calculator did not close", spec, polls)) return false;

    // Disks: the system volume's size and room, and each user's
    // limit. (This machine's disk has no partition table, so there are
    // no partitions to list: the `update` row lists a card's.)
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher for Disks");
    if (!try waitLogN(log_path, launcher_ready_line, 11, "the launcher did not open for Disks", spec, polls)) return false;
    if (!q.typeText("disks") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Disks");
    if (!try waitLogN(log_path, "disks: system volume ", 1, "Disks did not read the system volume", spec, polls)) return false;
    if (std.mem.indexOf(u8, readLog(log_path), "disks: system volume This program was not shown") != null) return sfail(spec, log_path, "Disks was not shown the system volume");
    _ = waitListGeom(spec, log_path, polls, "homes") orelse return sfail(spec, log_path, "Disks did not list the users' room");
    if (listCount(readLog(log_path), "homes") != 2) return sfail(spec, log_path, "Disks did not list both users");
    if (!try waitLogN(log_path, "topbar: active Disks", 1, "Disks did not come to the front", spec, polls)) return false;
    sleepMs(400);
    _ = q.screendump(check_dir ++ "/disks.ppm");
    const closed_before_disks = countOccurrences(readLog(log_path), "gui: closed");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Disks");
    if (!try waitLogN(log_path, "gui: closed", closed_before_disks + 1, "Disks did not close", spec, polls)) return false;

    // Permissions: what each application was handed, from the init
    // that handed it. The first application in the list is selected
    // and its reach is shown.
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher for Permissions");
    if (!try waitLogN(log_path, launcher_ready_line, 12, "the launcher did not open for Permissions", spec, polls)) return false;
    if (!q.typeText("permissions") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Permissions");
    if (!try waitLogN(log_path, "permissions: ", 1, "Permissions did not ask the session's init", spec, polls)) return false;
    const units = waitListGeom(spec, log_path, polls, "units") orelse return sfail(spec, log_path, "Permissions did not list the applications");
    if (listCount(readLog(log_path), "units") < 12) return sfail(spec, log_path, "Permissions listed fewer applications than the session has");
    if (!try waitLogN(log_path, "topbar: active Permissions", 1, "Permissions did not come to the front", spec, polls)) return false;
    sleepMs(400);
    if (!clickScanout(&q, units[0], units[1] + units[2] / 2)) return sfail(spec, log_path, "select an application");
    if (!try waitLogN(log_path, "permissions: showing ", 1, "the application's reach was not shown", spec, polls)) return false;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/permissions.ppm");
    const closed_before_perm = countOccurrences(readLog(log_path), "gui: closed");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Permissions");
    if (!try waitLogN(log_path, "gui: closed", closed_before_perm + 1, "Permissions did not close", spec, polls)) return false;

    // Log out from the top bar — its menu sits above the windows — ending the
    // whole session.
    return desktopLogout(spec, log_path, polls, &q);
}

/// Bob's desktop with Settings open — the shared opening of the three
/// non-admin desktop drills (guishellro, display, largetext). Sign in as
/// bob (no `admin: true`), wait for the bar and dock, launch Settings from
/// the dock and confirm the admin gate: admin=false, read-only system pane.
fn bobSettingsOpen(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    if (!try desktopSignIn(spec, log_path, polls, q, "bob", "bob-pass")) return false;
    if (!try waitLogN(log_path, "topbar: ready", 1, "the desktop top bar never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "dock: ready", 1, "the desktop dock never came up", spec, polls)) return false;
    // Launch settings from the dock; bob is not an admin.
    const set = try waitDockItem(spec, log_path, polls, 0, 1, "could not parse the dock's Settings pill") orelse return false;
    if (!clickScanout(q, set[0], set[1])) {
        reportFailure(spec.name, "QMP could not click the Settings pill", log_path);
        return false;
    }
    if (!try waitLogN(log_path, "gui: ready", 2, "bob's settings window never opened", spec, polls)) return false;
    if (!try waitLogN(log_path, "settings: admin=false", 1, "bob was wrongly treated as an administrator", spec, polls)) return false;
    if (!try waitLogN(log_path, "settings: system read-only", 1, "bob's system pane was not read-only", spec, polls)) return false;
    sleepMs(500);
    return true;
}

/// Settings' Keyboard tab, for bob (no administrator: the keyboard is
/// his session's, not the machine's): German found by its name and
/// added, put first with Up, and Menu chosen as the Compose key. Each
/// change is in force at once (keysvc says the session's list and the
/// one typing) and kept in his home (`settings: keyboard … applied`, and
/// not "(not saved)").
fn keyboardPageDrive(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    const kb_tab = tabCenter(readLog(log_path), "tabs", 5) orelse return sfail(spec, log_path, "find the Keyboard tab");
    if (!clickScanout(q, kb_tab[0], kb_tab[1])) return sfail(spec, log_path, "click the Keyboard tab");
    _ = waitListGeom(spec, log_path, polls, "kball") orelse return sfail(spec, log_path, "the Keyboard tab's layouts were not laid out");
    if (listCount(readLog(log_path), "kball") < 30) return sfail(spec, log_path, "the Keyboard tab does not list the seat's layouts");
    const find = widgetCenter(readLog(log_path), "kbfind-0") orelse return sfail(spec, log_path, "no layout search field was logged");
    if (!clickScanout(q, find[0], find[1])) return sfail(spec, log_path, "click the layout search field");
    sleepMs(200);
    if (!q.typeText("de") or !q.sendKey("ret")) return sfail(spec, log_path, "type the layout search");
    if (!waitListCount(spec, log_path, polls, "kball", 1)) return sfail(spec, log_path, "a search for de did not leave one layout");
    const all = parseListGeom(readLog(log_path), "kball") orelse return sfail(spec, log_path, "the found layout's row");
    if (!clickScanout(q, all[0], all[1] + all[2] / 2)) return sfail(spec, log_path, "select German");
    sleepMs(300);
    // Add is drawn (and logged) once a layout is selected.
    if (!try waitLogN(log_path, "gui: widget kbaddbtn at", 1, "selecting German did not offer Add", spec, polls)) return false;
    const add = widgetCenter(readLog(log_path), "kbaddbtn") orelse return sfail(spec, log_path, "no Add button was logged");
    if (!clickScanout(q, add[0], add[1])) return sfail(spec, log_path, "click Add");
    if (!try waitLogN(log_path, "settings: keyboard layouts us de applied", 1, "Settings did not add German to bob's layouts", spec, polls)) return false;
    if (!try waitLogN(log_path, "keysvc: the session's layouts: us de; typing us", 1, "the seat did not take bob's two layouts", spec, polls)) return false;
    // German was selected in his list as it was added: Up puts it first,
    // and the first types.
    if (!waitListCount(spec, log_path, polls, "kbmine", 2)) return sfail(spec, log_path, "bob's list did not show two layouts");
    sleepMs(300);
    if (!try waitLogN(log_path, "gui: widget kbup at", 1, "German, selected, was not offered Up", spec, polls)) return false;
    const up = widgetCenter(readLog(log_path), "kbup") orelse return sfail(spec, log_path, "no Up button was logged");
    if (!clickScanout(q, up[0], up[1])) return sfail(spec, log_path, "click Up");
    if (!try waitLogN(log_path, "settings: keyboard layouts de us applied", 1, "Up did not put German first", spec, polls)) return false;
    if (!try waitLogN(log_path, "keysvc: the session chose de", 1, "the first of bob's layouts does not type", spec, polls)) return false;
    sleepMs(300);
    const menu = tabCenter(readLog(log_path), "kbcompose", 2) orelse return sfail(spec, log_path, "find the Compose key's Menu");
    if (!clickScanout(q, menu[0], menu[1])) return sfail(spec, log_path, "click Menu for the Compose key");
    if (!try waitLogN(log_path, "settings: keyboard compose menu applied", 1, "Settings did not choose Menu for the Compose key", spec, polls)) return false;
    if (!try waitLogN(log_path, "keysvc: the Compose key is Menu", 1, "the seat did not take the Compose key", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "(not saved)") != 0) return sfail(spec, log_path, "bob's keyboard settings were not kept in his home");
    sleepMs(400);
    _ = q.screendump(check_dir ++ "/settings-keyboard-bob.ppm");
    // A toolkit field on German: the zone search, typed with the keys a
    // US keyboard has at Y, U, R, I, C, H. German's Y key is printed Z,
    // so it finds Zurich (on US it would be "yurich", and nothing).
    const time_tab = tabCenter(readLog(log_path), "tabs", 3) orelse return sfail(spec, log_path, "find the Date & Time tab again");
    if (!clickScanout(q, time_tab[0], time_tab[1])) return sfail(spec, log_path, "click the Date & Time tab again");
    _ = waitListGeom(spec, log_path, polls, "zones") orelse return sfail(spec, log_path, "the zone list was not laid out again");
    const zf = widgetCenter(readLog(log_path), "zfind-0") orelse return sfail(spec, log_path, "no zone search field was logged again");
    if (!clickScanout(q, zf[0], zf[1])) return sfail(spec, log_path, "click the zone search field again");
    sleepMs(200);
    // Cmd-A: Select All by the key printed A (German's is where US has it).
    if (!q.chord("meta_l", "a")) return sfail(spec, log_path, "select the search's text");
    sleepMs(100);
    // (The list's line is logged when its geometry changes: one zone
    // found, as Kolkata was, logs nothing new. The search is done when
    // its action is.)
    const finds = countOccurrences(readLog(log_path), "gui: action zfind");
    for ([_][]const u8{ "y", "u", "r", "i", "c", "h", "ret" }) |k| {
        if (!q.sendKey(k)) return sfail(spec, log_path, "type on German");
        sleepMs(40);
    }
    if (!try waitLogN(log_path, "gui: action zfind", finds + 1, "the zone search typed on German was not submitted", spec, polls)) return false;
    sleepMs(500);
    if (!waitListCount(spec, log_path, polls, "zones", 1)) return sfail(spec, log_path, "typed on German, the zone search did not find one zone");
    // The one found is Zurich: used, the locale service says so.
    const zr = parseListGeom(readLog(log_path), "zones") orelse return sfail(spec, log_path, "the found zone's row");
    if (!clickScanout(q, zr[0], zr[1] + zr[2] / 2)) return sfail(spec, log_path, "select the found zone");
    sleepMs(300);
    const use = widgetCenter(readLog(log_path), "zuse") orelse return sfail(spec, log_path, "no Use button was logged again");
    if (!clickScanout(q, use[0], use[1])) return sfail(spec, log_path, "click Use this zone again");
    if (!try waitLogN(log_path, "locale: zone Europe/Zurich", 1, "typed on German, the search did not find Zurich (the layout did not reach the toolkit's field)", spec, polls)) return false;
    return true;
}

/// The non-admin composed-desktop drill (`guishellro`): the same desktop, but
/// the host signs in as bob (no `admin: true`). The dock launches settings,
/// which must report admin=false and a read-only system pane — the admin gate
/// on the composed desktop — then a font-scale round trip, then the top bar
/// logs bob out. The display and large-text exercises that once followed
/// here are their own drills (`display`, `largetext`): chained, the three
/// ran 47s on an idle M3 against the kernel's 60s HANG watchdog and tripped
/// it under load.
fn guishellroDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!try bobSettingsOpen(spec, log_path, polls, &q)) return false;
    // Reopen Settings in the same process after each Apply. Both cached
    // metrics and the resident bars must follow 1.5 -> 1.0 -> 1.5 (on a
    // `+1x` row, whose session starts at 1.0, 1.0 -> 1.5 -> 1.0).
    const initial_small = widgetCenter(readLog(log_path), "smaller") orelse return sfail(spec, log_path, "initial font geometry");
    const steps: [2][]const u8 = if (onex) .{ "larger", "smaller" } else .{ "smaller", "larger" };
    for (steps, 0..) |id, pass| {
        const button = widgetCenter(readLog(log_path), id) orelse return sfail(spec, log_path, "font size button");
        for (0..2) |_| {
            if (!clickScanout(&q, button[0], button[1])) return sfail(spec, log_path, "change font size");
            sleepMs(120);
        }
        const apply = widgetCenter(readLog(log_path), "apply") orelse return sfail(spec, log_path, "Apply geometry");
        if (!clickScanout(&q, apply[0], apply[1])) return sfail(spec, log_path, "apply font size");
        if (!try waitLogN(log_path, "gui: ready", 3 + pass, "Settings did not reopen after scaling", spec, polls)) return false;
        sleepMs(600); // resident bars refresh and publish their new hit boxes
        const current = widgetCenter(readLog(log_path), "smaller") orelse return sfail(spec, log_path, "scaled font geometry");
        if (pass == 0 and current[1] == initial_small[1]) return sfail(spec, log_path, "scale did not reflow Settings");
        if (pass == 1 and current[1] != initial_small[1]) return sfail(spec, log_path, "font geometry drifted after round trip");
        _ = q.screendump(if ((pass == 0) != onex) check_dir ++ "/settings-scale-100.ppm" else check_dir ++ "/settings-scale-150.ppm");
    }
    // High contrast, applied live, must reach every piece of chrome: the
    // top bar, the dock, Settings' own title band and the compositor's
    // ground all paint the palette's extreme (pure black in the dark
    // theme), and the slate ground comes back when the switch is turned
    // off again. Probed at points no text or pill covers.
    // Then the light theme the same way (the drill config locks colours,
    // not the theme): the bar and the dock paint the light surface, the
    // ground the light grey, and the dark slate comes back.
    const Pass = struct { id: []const u8, name: []const u8, bar: [3]u8, ground: [3]u8 };
    const passes = [_]Pass{
        .{ .id = "contrast", .name = "contrast-high", .bar = .{ 0, 0, 0 }, .ground = .{ 0, 0, 0 } },
        .{ .id = "contrast", .name = "contrast-normal", .bar = .{ 0x22, 0x25, 0x2a }, .ground = .{ 0x20, 0x28, 0x30 } },
        .{ .id = "theme", .name = "theme-light", .bar = .{ 0xff, 0xff, 0xff }, .ground = .{ 0xd6, 0xda, 0xe0 } },
        .{ .id = "theme", .name = "theme-dark", .bar = .{ 0x22, 0x25, 0x2a }, .ground = .{ 0x20, 0x28, 0x30 } },
    };
    for (passes, 0..) |pass, i| {
        const sw = widgetCenter(readLog(log_path), pass.id) orelse return sfail(spec, log_path, "appearance switch geometry");
        if (!clickScanout(&q, sw[0], sw[1])) return sfail(spec, log_path, "flip an appearance switch");
        sleepMs(150);
        const apply = widgetCenter(readLog(log_path), "apply") orelse return sfail(spec, log_path, "Apply geometry");
        if (!clickScanout(&q, apply[0], apply[1])) return sfail(spec, log_path, "apply the appearance");
        if (!try waitLogN(log_path, "gui: ready", 5 + i, "Settings did not reopen after the appearance change", spec, polls)) return false;
        // The ground follows at once and the bar within its 100 ms tick,
        // but the dock repaints on its own once-a-second tick: wait for
        // it to say it has, not for a guess at how long that takes (a
        // fixed 700 ms photographed the old dock about one run in six).
        if (!try waitLogN(log_path, "dock: appearance applied", 1 + i, "the dock did not follow the appearance change", spec, polls)) return false;
        sleepMs(250); // the bar's tick, and the compositor's flush of both
        var pb: [80]u8 = undefined;
        const ppm = std.fmt.bufPrint(&pb, "{s}/settings-{s}.ppm", .{ check_dir, pass.name }) catch return false;
        if (!q.screendump(ppm)) return sfail(spec, log_path, "appearance screendump");
        const img = readPpm(ppm) orelse return sfail(spec, log_path, "appearance screendump unreadable");
        const Probe = struct { x: usize, y: usize, what: []const u8, want: [3]u8 };
        const probes = [_]Probe{
            .{ .x = 600, .y = 4, .what = "top bar", .want = pass.bar },
            .{ .x = 20, .y = screenH() - 4, .what = "dock", .want = pass.bar },
            .{ .x = 100, .y = 300, .what = "desktop ground", .want = pass.ground },
        };
        for (probes) |pr| {
            const got = pixelAt(img, pr.x, pr.y);
            if (!eqRgb(got, pr.want[0], pr.want[1], pr.want[2])) {
                std.debug.print("[FAIL] {s}: {s} at ({d},{d}) is {any}, wanted {any} after {s}\n", .{ spec.name, pr.what, pr.x, pr.y, got, pr.want, pass.name });
                return sfail(spec, log_path, "chrome did not follow the appearance change");
            }
        }
    }
    // Settings' own menus in the bar: open "Settings", open its nested
    // "Appearance", pick "High contrast" — the compositor routes the
    // application key and the runtime fires the switch's id. Escape then
    // leaves things as they were (the switch flipped but not applied).
    {
        const menu = topbarMenu(readLog(log_path), "Settings") orelse return sfail(spec, log_path, "the bar did not show Settings' own menu");
        const popups = countOccurrences(readLog(log_path), "topbar: popup at");
        if (!clickScanout(&q, menu[0], menu[1])) return sfail(spec, log_path, "open the Settings menu");
        if (!try waitLogN(log_path, "topbar: popup at", popups + 1, "the Settings menu did not open", spec, polls)) return false;
        const appearance = popupItem(readLog(log_path), "Appearance") orelse return sfail(spec, log_path, "find the Appearance row");
        if (!clickScanout(&q, appearance[0], appearance[1])) return sfail(spec, log_path, "open the Appearance submenu");
        if (!try waitLogN(log_path, "topbar: popup at", popups + 2, "the Appearance submenu did not open", spec, polls)) return false;
        sleepMs(200);
        _ = q.screendump(check_dir ++ "/settings-submenu.ppm");
        const row = popupItem(readLog(log_path), "High contrast") orelse return sfail(spec, log_path, "find the High contrast row");
        const fired_before = countOccurrences(readLog(log_path), "gui: menu item contrast");
        const accepted_before = countOccurrences(readLog(log_path), "accepted=true");
        const menus_before = countOccurrences(readLog(log_path), "topbar: custom menus");
        if (!clickScanout(&q, row[0], row[1])) return sfail(spec, log_path, "pick High contrast");
        if (!try waitLogN(log_path, "gui: menu item contrast", fired_before + 1, "the submenu item did not reach Settings", spec, polls)) return false;
        if (!try waitLogN(log_path, "accepted=true", accepted_before + 1, "the compositor refused the application key", spec, polls)) return false;
        // The bar has the menus the change made before the menu is
        // opened again: a fixed third of a second was not that, with
        // the gate's other drills running (Settings took 1.3 s, the
        // menu was reopened on the old label, 2026-12-10).
        if (!try waitLogN(log_path, "topbar: custom menus", menus_before + 1, "the bar did not get the menus the change made", spec, polls)) return false;
        sleepMs(300);
        // The view carries the menus, so the item now reads with a mark;
        // and Text size nests a level deeper: Larger, then Smaller (two
        // trips, a selection closes the menus), leaving the scale as it was.
        const trips = [_]struct { leaf: []const u8, id: []const u8 }{ .{ .leaf = "Larger", .id = "larger" }, .{ .leaf = "Smaller", .id = "smaller" } };
        for (trips, 0..) |trip, ti| {
            const popups_now = countOccurrences(readLog(log_path), "topbar: popup at");
            const menu_again = topbarMenu(readLog(log_path), "Settings") orelse return sfail(spec, log_path, "the Settings menu after the change");
            if (!clickScanout(&q, menu_again[0], menu_again[1])) return sfail(spec, log_path, "reopen the Settings menu");
            if (!try waitLogN(log_path, "topbar: popup at", popups_now + 1, "the Settings menu did not reopen", spec, polls)) return false;
            const appearance_again = popupItem(readLog(log_path), "Appearance") orelse return sfail(spec, log_path, "find the Appearance row again");
            if (!clickScanout(&q, appearance_again[0], appearance_again[1])) return sfail(spec, log_path, "reopen the Appearance submenu");
            if (!try waitLogN(log_path, "topbar: popup at", popups_now + 2, "the Appearance submenu did not reopen", spec, polls)) return false;
            if (ti == 0 and !try waitLogN(log_path, "High contrast \xe2\x9c\x93", 1, "the live menu label did not follow the state", spec, polls)) return false;
            const size_row = popupItem(readLog(log_path), "Text size") orelse return sfail(spec, log_path, "find the Text size row");
            if (!clickScanout(&q, size_row[0], size_row[1])) return sfail(spec, log_path, "open the Text size submenu");
            if (!try waitLogN(log_path, "topbar: popup at", popups_now + 3, "the Text size submenu (three deep) did not open", spec, polls)) return false;
            sleepMs(200);
            if (ti == 0) _ = q.screendump(check_dir ++ "/settings-submenu-deep.ppm");
            const leaf = popupItem(readLog(log_path), trip.leaf) orelse return sfail(spec, log_path, "find the size row");
            var fb: [48]u8 = undefined;
            const fired_line = std.fmt.bufPrint(&fb, "gui: menu item {s}", .{trip.id}) catch return false;
            const fired_now = countOccurrences(readLog(log_path), fired_line);
            if (!clickScanout(&q, leaf[0], leaf[1])) return sfail(spec, log_path, "pick a size");
            if (!try waitLogN(log_path, fired_line, fired_now + 1, "the three-deep item did not reach Settings", spec, polls)) return false;
            sleepMs(300);
        }
        // Flip the switch back by hand, then Cmd S: the chord the "Apply
        // changes" item names as its shortcut fires it (a no-op apply here).
        const contrast = widgetCenter(readLog(log_path), "contrast") orelse return sfail(spec, log_path, "contrast switch geometry");
        if (!clickScanout(&q, contrast[0], contrast[1])) return sfail(spec, log_path, "unflip the contrast switch");
        sleepMs(150);
        const ready = countOccurrences(readLog(log_path), "gui: ready");
        if (!q.chord("meta_l", "s")) return sfail(spec, log_path, "press Cmd S");
        if (!try waitLogN(log_path, "gui: shortcut apply", 1, "Cmd S did not fire the Apply item", spec, polls)) return false;
        if (!try waitLogN(log_path, "gui: ready", ready + 1, "Settings did not reopen after the shortcut apply", spec, polls)) return false;
        sleepMs(300);
    }
    // A non-administrator's Activity: the session init refuses the unit's
    // introspect grant, and the System tab says so instead of listing the
    // machine. Open it from the launcher, look, and close it.
    const closed_before = countOccurrences(readLog(log_path), "gui: closed");
    if (!q.chord2("shift", "meta_l", "w")) return sfail(spec, log_path, "close Settings");
    if (!try waitLogN(log_path, "gui: closed", closed_before + 1, "Settings did not close before the Activity step", spec, polls)) return false;
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher");
    if (!try waitLogN(log_path, launcher_ready_line, 1, "the launcher did not open for Activity", spec, polls)) return false;
    const act_tabs = countOccurrences(readLog(log_path), "gui: tab tabs 1 at");
    const act_front = countOccurrences(readLog(log_path), "topbar: active Activity");
    if (!q.typeText("activity") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Activity");
    if (!try waitLogN(log_path, "init: introspect grant refused (not an administrator's session): activity", 1, "the session init did not refuse the introspect grant", spec, polls)) return false;
    if (!try waitLogN(log_path, "activity: machine cores=", 1, "Activity never came up for bob", spec, polls)) return false;
    // Its tabs laid out and its window in front before the click: half
    // a second was not that under the gate's load, and a click on a
    // window not yet in front brings it forward and presses nothing
    // (the drill sat out its two minutes there, 2026-12-09 and -10).
    if (!try waitLogN(log_path, "gui: tab tabs 1 at", act_tabs + 1, "Activity's tabs were not laid out", spec, polls)) return false;
    if (!try waitLogN(log_path, "topbar: active Activity", act_front + 1, "Activity did not come to the front", spec, polls)) return false;
    sleepMs(500);
    const tab = tabCenter(readLog(log_path), "tabs", 1) orelse return sfail(spec, log_path, "find the System tab");
    if (!clickScanout(&q, tab[0], tab[1])) return sfail(spec, log_path, "click the System tab");
    if (!try waitLogN(log_path, "activity: system unavailable", 1, "the System tab did not report the missing grant", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "activity: system domains=") != 0) return sfail(spec, log_path, "a non-administrator listed the machine's domains");
    sleepMs(300);
    // Logs for bob: the grant is refused, the table says so, no line of
    // the machine's log is read; and the kept log, which this disk has
    // (the log keeper keeps this boot), is not handed to him.
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher for Logs");
    if (!try waitLogN(log_path, launcher_ready_line, 2, "the launcher did not open for Logs", spec, polls)) return false;
    if (!q.typeText("logs") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Logs");
    if (!try waitLogN(log_path, "init: introspect grant refused (not an administrator's session): console", 1, "the session init did not refuse Logs' introspect grant", spec, polls)) return false;
    if (!try waitLogN(log_path, "console: unavailable", 1, "Logs did not report the missing grant", spec, polls)) return false;
    if (!try waitLogN(log_path, "console: no kept logs (no logs view)", 1, "Logs did not report the kept log missing", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "logkeep: keeping this boot's log as boot 1") != 1) return sfail(spec, log_path, "have the log keeper keep the boot bob looks at");
    if (countOccurrences(readLog(log_path), "console: up total=") != 0) return sfail(spec, log_path, "a non-administrator read the machine's log");
    if (countOccurrences(readLog(log_path), "console: kept boots=") != 0) return sfail(spec, log_path, "a non-administrator read the kept log");
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/console-bob.ppm");
    const closed_before_console = countOccurrences(readLog(log_path), "gui: closed");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Logs");
    if (!try waitLogN(log_path, "gui: closed", closed_before_console + 1, "Logs did not close for bob", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/activity-bob.ppm");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Activity");
    if (!try waitLogN(log_path, "activity: closed", 1, "Activity did not close", spec, polls)) return false;
    // The Network tab for a non-administrator: the interface is listed, its
    // facts shown, and there is no Apply — the session holds no control cap.
    const settings_before = countOccurrences(readLog(log_path), "settings: network read-only");
    if (!q.chord("meta_l", "spc")) return sfail(spec, log_path, "open the launcher for Settings");
    if (!try waitLogN(log_path, launcher_ready_line, 3, "the launcher did not open for Settings", spec, polls)) return false;
    const tabs_bob = countOccurrences(readLog(log_path), "gui: tab tabs 2 at");
    if (!q.typeText("settings") or !q.sendKey("ret")) return sfail(spec, log_path, "launch Settings");
    if (!try waitLogN(log_path, "settings: network read-only", settings_before + 1, "Settings did not reopen for bob", spec, polls)) return false;
    if (!try waitLogN(log_path, "gui: tab tabs 2 at", tabs_bob + 1, "the Network tab was not logged for bob", spec, polls)) return false;
    sleepMs(400);
    const net_tab = tabCenter(readLog(log_path), "tabs", 2) orelse return sfail(spec, log_path, "find the Network tab");
    if (!clickScanout(&q, net_tab[0], net_tab[1])) return sfail(spec, log_path, "click the Network tab");
    const ifaces = waitListGeom(spec, log_path, polls, "ifaces") orelse return sfail(spec, log_path, "the interface list was not laid out for bob");
    if (listCount(readLog(log_path), "ifaces") != 2) return sfail(spec, log_path, "bob's interface list did not show both NICs");
    if (!clickScanout(&q, ifaces[0], ifaces[1] + ifaces[2] / 2)) return sfail(spec, log_path, "select the interface");
    if (!try waitLogN(log_path, "gui: tab netmode 1 at", 1, "the mode switch never appeared for bob", spec, polls)) return false;
    sleepMs(300);
    if (countOccurrences(readLog(log_path), "gui: widget netapply at") != 0) return sfail(spec, log_path, "a non-administrator was offered Apply");
    _ = q.screendump(check_dir ++ "/settings-network-bob.ppm");
    // Date & Time: bob, who is no administrator, finds a zone by name,
    // takes it for his own sessions, and the locale service has it; he
    // is not offered the system's default.
    const time_tab = tabCenter(readLog(log_path), "tabs", 3) orelse return sfail(spec, log_path, "find the Date & Time tab");
    if (!clickScanout(&q, time_tab[0], time_tab[1])) return sfail(spec, log_path, "click the Date & Time tab");
    _ = waitListGeom(spec, log_path, polls, "zones") orelse return sfail(spec, log_path, "the zone list was not laid out");
    if (listCount(readLog(log_path), "zones") < 300) return sfail(spec, log_path, "the zone list is short of the database");
    const zfind = widgetCenter(readLog(log_path), "zfind-0") orelse return sfail(spec, log_path, "no zone search field was logged");
    if (!clickScanout(&q, zfind[0], zfind[1])) return sfail(spec, log_path, "click the zone search field");
    sleepMs(200);
    if (!q.typeText("kolkata") or !q.sendKey("ret")) return sfail(spec, log_path, "type the zone search");
    if (!waitListCount(spec, log_path, polls, "zones", 1)) return sfail(spec, log_path, "a search for kolkata did not leave one zone");
    const zrows = parseListGeom(readLog(log_path), "zones") orelse return sfail(spec, log_path, "the found zone's row");
    if (!clickScanout(&q, zrows[0], zrows[1] + zrows[2] / 2)) return sfail(spec, log_path, "select the zone");
    sleepMs(300);
    const zuse = widgetCenter(readLog(log_path), "zuse") orelse return sfail(spec, log_path, "no Use button was logged");
    if (!clickScanout(&q, zuse[0], zuse[1])) return sfail(spec, log_path, "click Use this zone");
    if (!try waitLogN(log_path, "locale: zone Asia/Kolkata", 1, "bob's zone did not reach the locale service", spec, polls)) return false;
    if (countOccurrences(readLog(log_path), "gui: widget zsys at") != 0) return sfail(spec, log_path, "a non-administrator was offered the system's zone");
    // The choice is a small file in bob's home, and is on the medium
    // within two seconds without his signing out: a machine restarted
    // from its console, or one that lost power, kept nothing a home
    // had been told since sign-in (the Pi's time zone, 2026-12-10).
    if (!try waitLogN(log_path, "homefs: what was written is committed within 2 s of it", 1, "bob's home did not commit his choice on its own", spec, polls)) return false;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/settings-time-bob.ppm");
    if (!try keyboardPageDrive(spec, log_path, polls, &q)) return false;
    const closed_before_net = countOccurrences(readLog(log_path), "gui: closed");
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Settings");
    if (!try waitLogN(log_path, "gui: closed", closed_before_net + 1, "Settings did not close for bob", spec, polls)) return false;
    return desktopLogout(spec, log_path, polls, &q);
}

/// The display-settings drill (`display`): bob's desktop, then live
/// resolution changes through Settings — preview, compositor-owned expiry
/// rollback after Settings dies mid-preview, a kept mode, and the dock
/// restoring the saved mode on restart — while a terminal stays alive and
/// reflows; then log out.
fn displayDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!try bobSettingsOpen(spec, log_path, polls, &q)) return false;
    if (!try outputSettingsDrive(spec, log_path, polls, &q)) return false;
    return desktopLogout(spec, log_path, polls, &q);
}

/// The large-text drill (`largetext`): bob's desktop at the maximum text
/// scale (3x) on the smallest output (1024x768) — Settings scrolls by
/// keyboard and wheel, and the Editor's global menus work behind resident
/// chrome; the scale is put back, then log out.
fn largetextDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!try bobSettingsOpen(spec, log_path, polls, &q)) return false;
    if (!try adaptiveSettingsDrive(spec, log_path, polls, &q)) return false;
    return desktopLogout(spec, log_path, polls, &q);
}

/// The login-with-console isolation drill (`lconsole`): login opens an
/// interactive msh on a graphical terminal. Wait for the shell to come
/// up, run a command and exit it, and confirm the session was real. If
/// the session ends BEFORE the shell comes up, that is the bug under
/// investigation — flag it (the log carries the shell's exit).
fn lconsoleDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "msh: up, serving the console") != null) break;
        if (std.mem.indexOf(u8, content, "login: session ok") != null or
            std.mem.indexOf(u8, content, "login: failed") != null)
        {
            reportFailure(spec.name, "the session ended before an interactive shell came up", log_path);
            return false;
        }
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "no interactive shell ever came up", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(200);
    _ = q.typeText("echo hi");
    _ = q.sendKey("ret");
    sleepMs(400);
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    _ = q.screendump(ppm_path);
    _ = q.typeText("exit");
    _ = q.sendKey("ret");
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "login: session ok who=alice") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the interactive session never ended from the typed exit", log_path);
            return false;
        }
    }
    return true;
}

/// The last "<marker>x=.. y=.. w=.. h=.. title=.." line: a window's frame
/// as its app logged it — x, y, w, h and the title bar's height.
fn frameAfter(path: []const u8, marker: []const u8) ?[5]u32 {
    const content = readLog(path);
    const at = std.mem.lastIndexOf(u8, content, marker) orelse return null;
    const line = content[at..];
    return .{ parseAfter(line, "x=") orelse return null, parseAfter(line, "y=") orelse return null, parseAfter(line, "w=") orelse return null, parseAfter(line, "h=") orelse return null, parseAfter(line, "title=") orelse return null };
}
/// The "grab=X,Y" of the last "<marker>" line: a spot of a window's title
/// row (scanout) that no header widget takes, where a drag or a double
/// click is the frame's.
fn grabAfter(path: []const u8, marker: []const u8) ?[2]u32 {
    const content = readLog(path);
    const at = std.mem.lastIndexOf(u8, content, marker) orelse return null;
    var line = content[at..];
    line = line[0 .. std.mem.indexOfScalar(u8, line, '\n') orelse line.len];
    const g = std.mem.indexOf(u8, line, "grab=") orelse return null;
    const rest = line[g + 5 ..];
    const comma = std.mem.indexOfScalar(u8, rest, ',') orelse return null;
    return .{ parseAfter(rest, "") orelse return null, parseAfter(rest[comma..], ",") orelse return null };
}
const ChooserFrame = struct {
    fn read(path: []const u8) ?[5]u32 {
        return frameAfter(path, "chooser: frame ");
    }
};

/// A step failed: `what` is the sentence the reader sees (a verb phrase
/// for an action — "click the Settings pill" — or a statement for a
/// condition), printed as it is.
fn sfail(spec: Spec, log_path: []const u8, what: []const u8) bool {
    reportFailure(spec.name, what, log_path);
    return false;
}

/// The interactive GUI session drill (gisession): the trusted GUI
/// login, then a real msh on the graphical terminal. Sign in on the
/// form; it closes and focus falls to the terminal, so the shell (which
/// login opened on it) gets the keyboard. Run a command and exit; the
/// shell taking our typed  is the interactive proof.
fn gisessionDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the login form never rendered", log_path);
            return false;
        }
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!q.typeText("alice")) return sfail(spec, log_path, "type user");
    sleepMs(100);
    _ = q.sendKey("tab");
    sleepMs(100);
    if (!q.typeText("alice-pass")) return sfail(spec, log_path, "type pass");
    sleepMs(100);
    _ = q.sendKey("tab");
    sleepMs(100);
    _ = q.sendKey("ret");
    // The form closes; the interactive shell comes up on the terminal.
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "msh: up, serving the console") != null) break;
        if (std.mem.indexOf(u8, content, "gui: sign-in refused") != null) {
            reportFailure(spec.name, "the login did not open an interactive session", log_path);
            return false;
        }
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "no interactive shell ever came up", log_path);
            return false;
        }
    }
    sleepMs(300);
    _ = q.typeText("echo hi");
    _ = q.sendKey("ret");
    sleepMs(400);
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    _ = q.screendump(ppm_path);
    _ = q.typeText("exit");
    _ = q.sendKey("ret");
    var k: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        k += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: session ok who=alice") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, k)) {
            reportFailure(spec.name, "the interactive session never ended from the typed exit", log_path);
            return false;
        }
    }
    return true;
}

/// The GUI crash-isolation drill (`gboom`): the app's `update` runs in a
/// worker domain. Once the window is up, the focused first button is
/// "boom", whose update runs away in unbounded recursion — the worker
/// domain faults. We wait for the runtime to log that it detected the
/// dead worker and recovered, then Tab to "increment" and fire it (proof
/// the runtime survived and update still works), then Tab to "quit". The
/// app's final value (`count=1`) confirms the increment landed after the
/// crash; the kernel's leak bar confirms the crashed domain was reclaimed.
fn gboomDrive(spec: Spec, log_path: []const u8, polls: *u64, run_no: u32) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: ready") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the gui app never rendered", log_path);
            return false;
        }
    }
    // The GUI here renders through fontsvc in filesystem mode: it loaded
    // its families from the mossfs fonts directory (the install path), not
    // the boot archive — so the family log must be tagged "(fs)".
    if (std.mem.indexOf(u8, readLog(log_path), "(fs)") == null) {
        reportFailure(spec.name, "fontsvc did not load fonts from the filesystem", log_path);
        return false;
    }
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // Enter fires the focused "boom" button: its update overflows the
    // worker's stack, so the worker domain faults.
    if (!q.sendKey("ret")) return sfail(spec, log_path, "type the boom key");
    // The runtime should notice the dead worker, re-spawn it, and log the
    // recovery — without this line, isolation did nothing.
    var m: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        m += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: update crashed — recovering") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, m)) {
            reportFailure(spec.name, "the runtime never reported recovering from the update crash", log_path);
            return false;
        }
    }
    if (run_no == 1) {
        // The runtime's line for the crash (seen above), then a second:
        // what the log keeper has to get it onto the disk before the
        // machine stops.
        sleepMs(1000);
        return true;
    }
    sleepMs(200);
    const ppm_path = try std.fmt.allocPrint(gpa, "{s}/{s}.ppm", .{ check_dir, spec.name });
    _ = q.screendump(ppm_path);
    // Tab to "increment" and fire it (count -> 1, proving update still
    // works after the crash), then Tab to "quit" and fire it to close.
    for ([_][]const u8{ "tab", "ret", "tab", "ret" }) |k| {
        if (!q.sendKey(k)) return sfail(spec, log_path, "type the recovery keys");
        sleepMs(150);
    }
    var k: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        k += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "gui: session survived count=1") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, k)) {
            reportFailure(spec.name, "the runtime did not survive the crash and increment afterward", log_path);
            return false;
        }
    }
    return true;
}

/// The net check's client side: once the script says it is serving,
/// fetch four pages through the port forward and check each answer.
fn httpProbe(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "script: serving http") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the script never started serving http", log_path);
            return false;
        }
    }
    // Each probe is one connection; the last request on it says close,
    // so the read runs to the close. Probe 5 pipelines two requests on a
    // kept connection; probe 6 sends a chunked body.
    const probes = [_]struct { req: []const u8, expect: []const u8, expect2: []const u8 }{
        .{ .req = "GET /hello HTTP/1.1\r\nHost: moss\r\nConnection: close\r\n\r\n", .expect = "\r\nDate: ", .expect2 = "\r\n\r\nhello from moss" },
        .{ .req = "GET /json HTTP/1.1\r\nHost: moss\r\nConnection: close\r\n\r\n", .expect = "Content-Type: application/json", .expect2 = "[{\"n\":1},{\"n\":2}]" },
        .{ .req = "POST /echo HTTP/1.1\r\nHost: moss\r\nContent-Length: 7\r\nConnection: close\r\n\r\npayload", .expect = "x-method: POST", .expect2 = "\r\n\r\npayload" },
        .{ .req = "GET /nope HTTP/1.1\r\nHost: moss\r\nConnection: close\r\n\r\n", .expect = "HTTP/1.1 404 Not Found", .expect2 = "no such page" },
        .{ .req = "GET /hello HTTP/1.1\r\nHost: moss\r\n\r\nGET /json HTTP/1.1\r\nHost: moss\r\nConnection: close\r\n\r\n", .expect = "Connection: keep-alive\r\n\r\nhello from moss", .expect2 = "Connection: close\r\n\r\n[{\"n\":1},{\"n\":2}]" },
        .{ .req = "POST /echo HTTP/1.1\r\nHost: moss\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n3\r\npay\r\n4\r\nload\r\n0\r\n\r\n", .expect = "x-method: POST", .expect2 = "Content-Length: 7\r\nConnection: close\r\n\r\npayload" },
    };
    for (probes, 0..) |p, i| {
        var conn: ?Io.net.Stream = null;
        for (0..50) |_| {
            conn = tcpConnect(httpPort()) catch {
                sleepMs(poll_ms);
                polls.* += 1;
                continue;
            };
            break;
        }
        const stream = conn orelse {
            reportFailure(spec.name, "could not connect to the script's http server", log_path);
            return false;
        };
        defer stream.close(io);
        sockSend(stream, p.req);
        var resp: std.ArrayList(u8) = .empty;
        var rbuf: [4096]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        reader.interface.appendRemainingUnlimited(gpa, &resp) catch {};
        if (std.mem.indexOf(u8, resp.items, p.expect) == null or std.mem.indexOf(u8, resp.items, p.expect2) == null) {
            std.debug.print("[FAIL] {s}: http probe {d} got:\n{s}\n", .{ spec.name, i, resp.items });
            reportFailure(spec.name, "an http probe answered wrong", log_path);
            return false;
        }
    }
    // A server lives as long as its script, and each request has memory
    // of its own that it gives back: a hundred requests of 16 KB each,
    // 1.6 MB of bodies read, handed to the handler and echoed, through
    // a script that has 1 MB. Before requests gave their memory back
    // this ended the script part of the way through.
    const body = [_]u8{'m'} ** (16 << 10);
    for (0..100) |k| {
        const stream = tcpConnect(httpPort()) catch {
            reportFailure(spec.name, "the script's http server stopped answering part way through a hundred requests", log_path);
            return false;
        };
        defer stream.close(io);
        sockSend(stream, "POST /echo HTTP/1.1\r\nHost: moss\r\nContent-Length: 16384\r\nConnection: close\r\n\r\n");
        sockSend(stream, &body);
        var resp: std.ArrayList(u8) = .empty;
        defer resp.deinit(gpa);
        var rbuf: [4096]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        reader.interface.appendRemainingUnlimited(gpa, &resp) catch {};
        if (std.mem.indexOf(u8, resp.items, "x-method: POST") == null or !std.mem.endsWith(u8, resp.items, body[0..4096]) or resp.items.len < body.len) {
            std.debug.print("[FAIL] {s}: large request {d} got {d} bytes:\n{s}\n", .{ spec.name, k, resp.items.len, resp.items[0..@min(resp.items.len, 300)] });
            reportFailure(spec.name, "the script's http server did not echo a large request", log_path);
            return false;
        }
    }
    return true;
}

/// The net check's TLS server side: once the script says it is serving
/// https, connect with `openssl s_client` (an independent TLS
/// implementation), verifying the moss server's certificate against the
/// drill's root, and check the page it serves.
fn tlsProbe(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;
        const content = readLog(log_path);
        if (std.mem.indexOf(u8, content, "script: serving https") != null) break;
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null or overdue(spec, n)) {
            reportFailure(spec.name, "the script never started serving https", log_path);
            return false;
        }
    }
    // Run under a shell so the HTTP request feeds openssl's stdin and its
    // diagnostics (the chain verification, any alert) land in a file we
    // can read on failure. -verify_return_error makes a bad chain a
    // nonzero exit; -ign_eof keeps the request from tearing the socket
    // down before the reply arrives.
    const err_file = "zig-out/check/tls-s_client.err";
    const cmd = try std.fmt.allocPrint(
        gpa,
        "printf 'GET / HTTP/1.1\\r\\nHost: tls.moss.test\\r\\nConnection: close\\r\\n\\r\\n' | " ++
            "openssl s_client -connect 127.0.0.1:{d} -servername tls.moss.test " ++
            "-CAfile lib/tls/moss-test-ca.pem -verify_return_error -quiet -ign_eof 2>{s}",
        .{ tlsSrvPort(), err_file },
    );
    var child = std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", cmd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |e| {
        std.debug.print("[FAIL] {s}: could not spawn openssl s_client: {s}\n", .{ spec.name, @errorName(e) });
        reportFailure(spec.name, "openssl s_client did not run", log_path);
        return false;
    };
    defer child.kill(io);
    var resp: std.ArrayList(u8) = .empty;
    var rbuf: [4096]u8 = undefined;
    var reader = child.stdout.?.reader(io, &rbuf);
    reader.interface.appendRemainingUnlimited(gpa, &resp) catch {};
    if (std.mem.indexOf(u8, resp.items, "secure hello from moss") == null) {
        const errs = cwd.readFileAlloc(io, err_file, gpa, .limited(4096)) catch "";
        std.debug.print("[FAIL] {s}: tls server probe got:\n{s}\n--- openssl stderr ---\n{s}\n", .{ spec.name, resp.items, errs });
        reportFailure(spec.name, "the tls server answered wrong or was not trusted", log_path);
        return false;
    }
    return true;
}

/// The dynamic-membership drill: three nodes on one L2 segment (node 1's
/// QEMU hosts the hub — hubport netdevs bridge its NIC to two socket
/// listeners, since mcast sockets do not deliver between processes on
/// this host). Node 2 boots with drill=1 and powers off mid-life; when
/// node 1 reports the death through the fabric's own membership, the
/// runner RELAUNCHES node 2 (drill=0) and node 1 must see the rejoin and
/// spawn on it again. The gossip proof is node 3's own "full mesh" log.
fn runCluster(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.log", .{ check_dir, spec.name });
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.log", .{ check_dir, spec.name });
    const log2b = try std.fmt.allocPrint(gpa, "{s}/{s}-node2-rejoin.log", .{ check_dir, spec.name });
    const log3 = try std.fmt.allocPrint(gpa, "{s}/{s}-node3.log", .{ check_dir, spec.name });
    for ([_][]const u8{ log1, log2, log2b, log3 }) |l| cwd.deleteFile(io, l) catch {};

    var args1: std.ArrayList([]const u8) = .empty;
    try appendBase(&args1, log1, bin, try std.fmt.allocPrint(gpa, "{s}-node1", .{spec.name}), "node=1");
    try args1.appendSlice(gpa, &.{
        "-netdev", "hubport,id=h1,hubid=0",
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s2,listen=127.0.0.1:{d}", .{clusterPort()}),
        "-netdev", "hubport,id=h2,hubid=0,netdev=s2",
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s3,listen=127.0.0.1:{d}", .{clusterPort2()}),
        "-netdev", "hubport,id=h3,hubid=0,netdev=s3",
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s9,listen=127.0.0.1:{d}", .{clusterPort3()}),
        "-netdev", "hubport,id=h9,hubid=0,netdev=s9",
    });
    const c1 = try startQemu(args1.items);
    defer c1.kill(io);
    sleepMs(1000);

    const c2 = try startQemu(try joinerArgs(try std.fmt.allocPrint(gpa, "{s}-node2", .{spec.name}), log2, bin, clusterPort(), "node=2 drill=1"));
    defer c2.kill(io);
    const c3 = try startQemu(try joinerArgs(try std.fmt.allocPrint(gpa, "{s}-node3", .{spec.name}), log3, bin, clusterPort2(), "node=3"));
    defer c3.kill(io);
    // The imposter: wrong fabric key; the handshake must refuse it.
    const log9 = try std.fmt.allocPrint(gpa, "{s}/{s}-node9.log", .{ check_dir, spec.name });
    cwd.deleteFile(io, log9) catch {};
    const c9 = try startQemu(try joinerArgs(try std.fmt.allocPrint(gpa, "{s}-node9", .{spec.name}), log9, bin, clusterPort3(), "node=9 badkey=1"));
    defer c9.kill(io);

    // Stage: wait for the death marker, then relaunch node 2 (the rejoin).
    var c2b: ?*std.process.Child = null;
    defer if (c2b) |c| c.kill(io);
    const death_deadline = 600; // polls
    var seen_death = false;
    var panicked = false;
    for (0..death_deadline) |_| {
        sleepMs(poll_ms);
        polls.* += 1;
        const content = readLog(log1);
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null) {
            panicked = true;
            break;
        }
        if (std.mem.indexOf(u8, content, "node 2 death detected") != null) {
            seen_death = true;
            break;
        }
    }
    if (!seen_death) {
        // A panic is node 1's own verdict, said in its log: not a death
        // that went unseen (what this said of every panic until
        // 2026-12-12).
        reportFailure(spec.name, if (panicked) "node 1 failed before node 2's death (its panic says why)" else "death never detected", log1);
        return false;
    }
    c2b = try startQemu(try joinerArgs(try std.fmt.allocPrint(gpa, "{s}-node2b", .{spec.name}), log2b, bin, clusterPort(), "node=2 drill=0"));

    // The verdict lives in node 1's log; the gossip proof in node 3's.
    const verdict = watch(log1, spec, spec.extra, polls);
    if (!verdict.ok) {
        reportFailure(spec.name, verdict.why, log1);
        return false;
    }
    const n3 = readLog(log3);
    if (std.mem.indexOf(u8, n3, "full mesh") == null) {
        reportFailure(spec.name, "node 3 never reached full mesh (gossip)", log3);
        return false;
    }
    if (std.mem.indexOf(u8, n3, "spawn refused on certificate grounds") == null) {
        reportFailure(spec.name, "node 3's unauthorized spawn was not refused", log3);
        return false;
    }
    if (std.mem.indexOf(u8, n3, "reached node 1's published service") == null) {
        reportFailure(spec.name, "node 3 never reached the published service (lookup)", log3);
        return false;
    }
    if (std.mem.indexOf(u8, n3, "rejoin attempt refused") == null) {
        reportFailure(spec.name, "node 3 was not refused after revocation", log3);
        return false;
    }
    // The revocation must have reached node 2 by gossip (its rejoin log).
    const n2b = readLog(log2b);
    if (std.mem.indexOf(u8, n2b, "revocation accepted from trust root") == null) {
        reportFailure(spec.name, "revocation never reached node 2 by gossip", log2b);
        return false;
    }
    const n9 = readLog(log9);
    if (std.mem.indexOf(u8, n9, "untrusted identity rejected") == null) {
        reportFailure(spec.name, "imposter was not rejected", log9);
        return false;
    }
    return true;
}

fn joinerArgs(label: []const u8, log_path: []const u8, bin: []const u8, port: u16, append: []const u8) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try appendBase(&args, log_path, bin, label, append);
    try args.appendSlice(gpa, &.{
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=n0,connect=127.0.0.1:{d}", .{port}),
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
    });
    return args.items;
}

/// The scripted developer-console session: boot the shell topology with
/// the virtio console on a TCP chardev, drive real commands through msh,
/// require each expected response, then `exit` and require the PASS
/// marker + leak check in the kernel log. A reader thread drains the
/// socket into a shared buffer the script polls — same poll-with-timeout
/// shape as the log watching.
const ConsoleTap = struct {
    stream: Io.net.Stream,
    /// Everything the console ever said in this session (a long script
    /// with tables and help text runs past 64 KB; the first size did,
    /// and every step after the overflow "hung").
    buf: [1 << 22]u8 = undefined,
    overflowed: bool = false,
    reader_done: bool = false,
    /// Reader thread appends bytes then releases len; the main thread
    /// acquires len and scans past its discard watermark. Single writer,
    /// single reader, append-only: no lock needed.
    len: std.atomic.Value(usize) = .init(0),
    start: usize = 0, // main-thread-only discard watermark

    fn readerLoop(t: *ConsoleTap) void {
        var chunk: [1024]u8 = undefined;
        defer t.reader_done = true;
        while (true) {
            const n = std.posix.read(t.stream.socket.handle, &chunk) catch |e| {
                std.debug.print("[FAIL] console tap: read failed: {t}\n", .{e});
                break;
            };
            if (n == 0) break;
            const old = t.len.load(.monotonic);
            const k = @min(n, t.buf.len - old);
            if (k == 0) {
                t.overflowed = true;
                std.debug.print("[FAIL] console tap overflowed ({d} bytes): the session said more than the tap holds\n", .{t.buf.len});
                break;
            }
            @memcpy(t.buf[old .. old + k], chunk[0..k]);
            t.len.store(old + k, .release);
        }
    }

    fn clear(t: *ConsoleTap) void {
        t.start = t.len.load(.acquire);
    }

    fn contains(t: *ConsoleTap, pat: []const u8) bool {
        const end = t.len.load(.acquire);
        if (end <= t.start) return false;
        return std.mem.indexOf(u8, t.buf[t.start..end], pat) != null;
    }

    /// What the console said since the step began (for a failure
    /// report: the step's own echo and whatever came back), on one line
    /// — a raw carriage return would hide the answer behind the echo.
    fn dumpRecent(t: *ConsoleTap) void {
        const end = t.len.load(.acquire);
        if (end <= t.start) return std.debug.print("       (the console said nothing)\n", .{});
        const got = t.buf[t.start..end];
        var shown: [700]u8 = undefined;
        var n: usize = 0;
        for (got[0..@min(got.len, 600)]) |ch| {
            if (ch == '\r') continue;
            if (ch == '\n') {
                @memcpy(shown[n .. n + 3], " | ");
                n += 3;
                continue;
            }
            shown[n] = ch;
            n += 1;
        }
        std.debug.print("       the console said: {s}\n       (tap: {d} bytes so far, reader {s})\n", .{ shown[0..n], end, if (t.reader_done) "gone" else "alive" });
    }

    /// The whole session so far, kept beside the kernel log on a failure.
    fn save(t: *ConsoleTap, path: []const u8) void {
        const end = t.len.load(.acquire);
        const f = cwd.createFile(io, path, .{ .truncate = true }) catch return;
        defer f.close(io);
        var wbuf: [4096]u8 = undefined;
        var w = f.writer(io, &wbuf);
        w.interface.writeAll(t.buf[0..end]) catch return;
        w.interface.flush() catch return;
        std.debug.print("       (console transcript kept as {s})\n", .{path});
    }

    /// The console line that contains `pat` (from the pattern to the end
    /// of its line), for reporting a measurement.
    fn line(t: *ConsoleTap, pat: []const u8) ?[]const u8 {
        const end = t.len.load(.acquire);
        if (end <= t.start) return null;
        const hay = t.buf[t.start..end];
        const at = std.mem.lastIndexOf(u8, hay, pat) orelse return null;
        var stop = at;
        while (stop < hay.len and hay[stop] != '\r' and hay[stop] != '\n') stop += 1;
        return hay[at..stop];
    }
};

/// A scripted step: `send` goes to the console (with "\r" unless raw),
/// then `expect` must appear (empty = only the prompt), then the prompt.
/// `running`: the line is still running when the step is over (the next
/// step is what ends it), so no prompt is waited for.
const Step = struct { send: []const u8, expect: []const u8, raw: bool = false, running: bool = false };

const shell_script = [_]Step{
    .{ .send = "help", .expect = "commands" },
    .{ .send = "clear", .expect = "\x1b[2J" },
    .{ .send = "ps", .expect = "shell" },
    .{ .send = "mem", .expect = "free_mb" },
    .{ .send = "df", .expect = "encrypted:   true" },
    .{ .send = "mkdir data/smoke", .expect = "" },
    .{ .send = "write data/smoke/hi.txt \"typed ipc all the way down\"", .expect = "" },
    .{ .send = "cat data/smoke/hi.txt", .expect = "typed ipc all the way down" },
    .{ .send = "ln data/smoke/l hi.txt", .expect = "" },
    .{ .send = "cat data/smoke/l", .expect = "typed ipc" },
    .{ .send = "stat data/smoke/l", .expect = "symlink" },
    .{ .send = "start greeter", .expect = "started" },
    .{ .send = "svc", .expect = "up" },
    .{ .send = "stop greeter", .expect = "stopped" },
    .{ .send = "nodes", .expect = "up" },
    .{ .send = "rspawn 9 9", .expect = "err no_peer" },
    .{ .send = "rm data/smoke/l", .expect = "" },
    .{ .send = "sync", .expect = "" },
    // The volume's compression: its own, changed through this view of
    // the whole volume, and a file stored again under the new one.
    .{ .send = "df | get compression", .expect = "normal" },
    .{ .send = "fs-compression fast", .expect = "stays as it is" },
    .{ .send = "df | get compression", .expect = "fast" },
    .{ .send = "recompress data/smoke", .expect = "files: 1" },
    .{ .send = "cat data/smoke/hi.txt", .expect = "typed ipc all the way down" },
    .{ .send = "fs-compression off? ", .expect = "off" },
    .{ .send = "fs-compression loud", .expect = "" },
    .{ .send = "fs-compression normal?", .expect = "normal" },
    .{ .send = "rand | len", .expect = "32" },
    // What the world decides is a result: `?` unwraps it, `match` takes
    // it apart, and an err is a word from the protocol.
    .{ .send = "ls img? | get name", .expect = "ps.msh" },
    .{ .send = "cat data/none", .expect = "err not_found" },
    .{ .send = "match (cat data/none) { ok $t => $t; err not_found => \"no such file\"; err $e => $e }", .expect = "no such file" },
    .{ .send = "ls | get name", .expect = "error: cannot take .name of a result" },
    // Programs return values: their tables compose with the language.
    .{ .send = "run ps? | where name == shell | get name", .expect = "shell" },
    .{ .send = "run ls data/smoke? | get name", .expect = "hi.txt" },
    .{ .send = "run nope", .expect = "err not_found" },
    // bench: the groups named (the program, run with the shell's figures).
    .{ .send = "bench list", .expect = "bench: groups machine pixels script web" },
    // The desired-state tool from the shell: users created once, then kept.
    .{ .send = "run apply? | where kind == user | len", .expect = "2" },
    // Two users and three settings (editor, locale, timezone).
    .{ .send = "run apply? | where action == kept | len", .expect = "5" },
    .{ .send = "ls conf/users? | get name", .expect = "alice.msh" },
    // A user marked absent goes — record and home; a missing name never
    // means that. Then the override is removed and the default re-applied,
    // so the second boot finds the same two users.
    .{ .send = "write conf/system.msh \"{ users: [ { name: alice, absent: true } ] }\"", .expect = "" },
    .{ .send = "run apply? | where action == removed | get name", .expect = "alice" },
    .{ .send = "ls conf/users? | get name", .expect = "bob.msh" },
    .{ .send = "ls home? | where name == alice | len", .expect = "0" },
    .{ .send = "rm conf/system.msh", .expect = "" },
    .{ .send = "run apply? | where action == created | get name", .expect = "alice" },
    // Functions, data files, scripts (the startup script defined `alive`).
    .{ .send = "def twice [x] { $x * 2 }; twice 21", .expect = "42" },
    // A file is replaced whole: the second write is all that is read,
    // and the new file it was written as is not left beside it.
    .{ .send = "write state/atom.txt \"one, and rather longer than the next\"; write state/atom.txt \"two\"; cat state/atom.txt", .expect = "two" },
    .{ .send = "(ls state)? | get name | filter { ($it | split \".~\" | len) > 1 } | len", .expect = "0" },
    .{ .send = "echo (write state \"not a file\")", .expect = "err denied" },
    // The documentation: `help` names the pages, `help PAGE` is that
    // page (docs/ipc.md from the archive) as text, and a page that is
    // not there is said not to be.
    .{ .send = "help", .expect = "a page at a time (help TOPIC)" },
    .{ .send = "help ipc", .expect = "the survivor is told, every time" },
    .{ .send = "help no-such-page", .expect = "no command or page called no-such-page" },
    // A command's own page, with the signature the interpreter checks.
    .{ .send = "help ls", .expect = "ls [path?: string]" },
    .{ .send = "help commands", .expect = "Every command msh can run" },
    .{ .send = "alive | where name == fs | len", .expect = "1" },
    .{ .send = "ls data/smoke? | to-data | save data/l.msh", .expect = "" },
    .{ .send = "open data/l.msh? | from-data | get name", .expect = "hi.txt" },
    .{ .send = "write data/s.msh \"let n = 7; \\$n + 1000\"", .expect = "" },
    .{ .send = "source data/s.msh", .expect = "1007" },
    // The language: typed pipelines, variables, control flow, redirection.
    .{ .send = "ls data/smoke? | where size > 0 | get name", .expect = "hi.txt" },
    .{ .send = "ls data/smoke? | select name size", .expect = "hi.txt  26" },
    .{ .send = "let n = (ls data/smoke? | len); if $n == 1 { echo \"one file\" } else { echo many }", .expect = "one file" },
    // A loop has no value of its own: what it gathered is shown.
    .{ .send = "let seen = \"\"; for f in (ls data/smoke? | get name) { let seen = $seen + \"file: ${f} \" }; $seen", .expect = "file: hi.txt" },
    .{ .send = "let i = 0; while $i < 3 { let i = $i + 1 }; $i", .expect = "3" },
    .{ .send = "tree data", .expect = "hi.txt" },
    .{ .send = "ls data/smoke? | select name > data/listing.txt", .expect = "" },
    .{ .send = "cat data/listing.txt", .expect = "hi.txt" },
    .{ .send = "echo hello world > data/hello.txt", .expect = "" },
    .{ .send = "cat data/hello.txt? | lines | first 1", .expect = "hello world" },
    .{ .send = "(stat data/smoke)?.type == dir", .expect = "true" },
    // mtime is the wall clock now (the first cut wrote seconds since boot).
    .{ .send = "(stat data/smoke/hi.txt)?.mtime > 1700000000", .expect = "true" },
    // mshl v3: functions as values, results, match, modules, typing.
    .{ .send = "[1, 2, 3, 4] | map { $it * 2 } | reduce 0 { $acc + $it }", .expect = "20" },
    .{ .send = "ls data/smoke? | filter { $it.size > 0 } | map { $it.name }", .expect = "hi.txt" },
    .{ .send = "def adder [n] { fn [x] { $x + $n } }; let add5 = (adder 5); $add5 10", .expect = "15" },
    .{ .send = "match (int nope) { ok $n => $n; err $e => echo \"bad: ${e}\" }", .expect = "bad: not a number: nope" },
    .{ .send = "match (try { frobnicate }) { ok _ => \"ran\"; err $e => \"caught: ${e}\" }", .expect = "caught: unknown command 'frobnicate'" },
    .{ .send = "def first-line [p] { (cat $p)? | lines | first 1 }; first-line data/smoke/hi.txt", .expect = "typed ipc all the way down" },
    .{ .send = "first-line data/none", .expect = "err not_found" },
    .{ .send = "write data/m.msh \"def double [x] { \\$x * 2 }; def quad [x] { double (double \\$x) }\"", .expect = "" },
    .{ .send = "let m = (use data/m.msh); $m.quad 4", .expect = "16" },
    .{ .send = "if 1 { echo x }", .expect = "error: if: condition is a int, not a bool" },
    .{ .send = "\"héllo\" | len", .expect = "5" },
    // Floats and the numeric tower: a float promotes an int, two ints stay integer.
    .{ .send = "1.5 * 4.0", .expect = "6.0" },
    .{ .send = "(float (ls data/smoke? | get size | first 1).0)? / 4.0", .expect = "6.5" },
    .{ .send = "1 + 1.5", .expect = "2.5" },
    .{ .send = "7 / 2", .expect = "3" },
    .{ .send = "2 == 2.0", .expect = "true" },
    // Shapes: checked where they run; every host command has a signature.
    .{ .send = "let e: { name: string, size: int } = (stat data/smoke/hi.txt)?; $e.size", .expect = "26" },
    .{ .send = "let e: { name: int } = (stat data/smoke/hi.txt)?", .expect = "error: let: e.name is hi.txt, not int" },
    .{ .send = "def size-of [p: string] -> int { (stat $p)?.size }; size-of data/smoke/hi.txt", .expect = "26" },
    .{ .send = "size-of 3", .expect = "error: size-of: p is 3, not string" },
    // Workers: a block runs in its own domain, called many times, then dropped.
    .{ .send = "let w = (spawn { $in + 1 })?; (5 | call $w)?", .expect = "6" },
    .{ .send = "let w = (spawn { $in * 10 })?; let a = (2 | call $w)?; let b = (3 | call $w)?; \"${a} ${b}\"", .expect = "20 30" },
    .{ .send = "let w = (spawn { (err \"boom\")? })?; 0 | call $w", .expect = "err boom" },
    .{ .send = "let w = (spawn { $in.x + $in.y })?; ({ x: 3, y: 4 } | call $w)?", .expect = "7" },
    .{ .send = "let w = (spawn { (int $in)? * 2 })?; (\"21\" | call $w)?", .expect = "42" },
    .{ .send = "let w = (spawn { (stat $in)?.size })?; (\"data/smoke/hi.txt\" | call $w)?", .expect = "26" },
    // A script (not the interactive shell) spawns workers too: run mshrun
    // on a script that offloads compute and a file stat to workers. A path
    // typed is read in the shell's view, where the archive is boot/.
    .{ .send = "run mshrun boot/scripts/worker-demo.msh?", .expect = "42 26" },
    // Async: start dispatches without blocking, await joins for the result.
    .{ .send = "let w = (spawn { (int $in)? * 2 })?; (21 | dispatch $w)?; (await $w)?", .expect = "42" },
    // Two workers started before either is awaited run in parallel.
    .{ .send = "let a = (spawn { (int $in)? + 1 })?; let b = (spawn { (int $in)? + 1 })?; (10 | dispatch $a)?; (20 | dispatch $b)?; let x = (await $a)?; let y = (await $b)?; \"${x} ${y}\"", .expect = "11 21" },
    // A handler error surfaces at await, as the collected result's err.
    .{ .send = "let w = (spawn { (err \"boom\")? })?; (0 | dispatch $w)?; await $w", .expect = "err boom" },
    // await with nothing started is an err, not a hang.
    .{ .send = "let w = (spawn { $in })?; await $w", .expect = "err nothing to await" },
    // race returns the first dispatched worker to finish: b (no sleep)
    // beats a (sleeps), so it comes back first, then a.
    .{ .send = "let a = (spawn { sleep 300; 1 })?; let b = (spawn { 2 })?; (0 | dispatch $a)?; (0 | dispatch $b)?; let f = (race [$a, $b])?; let v1 = (await $f)?; let s = (race [$a, $b])?; let v2 = (await $s)?; \"${v1} ${v2}\"", .expect = "2 1" },
    // race over workers none of which is dispatched is an err, not a hang.
    .{ .send = "let w = (spawn { $in })?; race [$w]", .expect = "err race: none of these workers is running" },
    // publish a worker to the pool under a service id, then reach it back
    // through lookup on this node (1) and call it — the fabric surface.
    .{ .send = "let pw = (spawn { (int $in)? * 2 })?; (publish \"myworker\" $pw)?; let svc = (lookup 1 \"myworker\")?; (21 | call $svc)?", .expect = "42" },
    // a published worker is reached only through lookup: a direct call errs.
    .{ .send = "(5 | call $pw)", .expect = "err the worker is published" },
    // dial a durable service unit: init starts and supervises it (no
    // keep-alive loop), and hands back a channel we call. Service 4 is
    // the doubler unit (conf/units/doubler.msh, mshrun in service mode).
    .{ .send = "let ds = (dial \"doubler\")?; (21 | call $ds)?", .expect = "42" },
    .{ .send = "match (stat data/smoke)?.type: dir | file | symlink { dir => \"a directory\"; file => \"a file\"; symlink => \"a link\" }", .expect = "a directory" },
    .{ .send = "match (stat data/smoke)?.type: dir | file | symlink { dir => 1; file => 2 }", .expect = "error: match: the arms do not cover symlink" },
    .{ .send = "stat 1", .expect = "error: stat: path is 1, not string" },
    .{ .send = "ls | stat data", .expect = "error: stat: takes no input, got a result" },
    .{ .send = "(signature stat).returns", .expect = "ok { name: string, type: file | dir | symlink, size: int, mtime: int } | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)" },
    .{ .send = "let S = shape (dir | file); $S", .expect = "dir | file" },
    .{ .send = "(signature map).params | get \"shape\"", .expect = "function" },
    .{ .send = "[1] | map 3", .expect = "error: map: f is 3, not function" },
    .{ .send = "(ls data/smoke? | check (signature ls).returns) | type", .expect = "result" },
    // The library: a module from the store, installed from the archive.
    .{ .send = "let math = (use math); [3, 1, 2] | $math.sum", .expect = "6" },
    .{ .send = "$math.clamp 15 0 10", .expect = "10" },
    .{ .send = "[1.0, 2.0, 6.0] | $math.mean", .expect = "3.0" },
    .{ .send = "use nope", .expect = "error: use: nope: not_found" },
    // Scripts as programs: mshrun runs a script under a manifest and
    // returns its last value; its errors are its exit.
    .{ .send = "write data/s2.msh \"[1, 2, 3] | map { \\$it * 3 } | reduce 0 { \\$acc + \\$it }\"", .expect = "" },
    .{ .send = "run mshrun data/s2.msh", .expect = "18" },
    .{ .send = "write data/s3.msh \"ls data/smoke? | where size > 0\"", .expect = "" },
    .{ .send = "run mshrun data/s3.msh? | get name", .expect = "hi.txt" },
    .{ .send = "write data/s4.msh \"frobnicate\"", .expect = "" },
    .{ .send = "run mshrun data/s4.msh", .expect = "unknown command 'frobnicate'" },
    .{ .send = "write data/s5.msh \"let m = (use math); [4, 5] | \\$m.product\"", .expect = "" },
    .{ .send = "run mshrun data/s5.msh", .expect = "20" },
    // The editor: tab completes a command, ctrl-c abandons the line.
    // A line that would never end is stopped from the keyboard: with
    // this shell's bound on a loop lifted, a Ctrl-C is what ends it, the
    // session goes on, and the bound, put back, ends the next one.
    .{ .send = "limits { loop_turns: null }", .expect = "list_items: 1000000" },
    .{ .send = "let spin = 0; while true { let spin = $spin + 1 }", .expect = "$spin + 1 }\r\n", .running = true },
    .{ .send = "\x03", .expect = "error: interrupted", .raw = true },
    .{ .send = "$spin > 1000", .expect = "true" },
    .{ .send = "limits { loop_turns: 100000 }", .expect = "loop_turns: 100000" },
    .{ .send = "while true { }", .expect = "while: more than 100000 turns" },
    // A function that calls itself and waits for the answer goes on
    // past this shell's stack, in pieces of stack taken as it deepens
    // and given back as it returns: three thousand deep here, where
    // forty was the end. One that never stops is refused, in words,
    // when it has taken what the shell allows (it was a fault that
    // ended the shell some thirty calls in). One whose last act is
    // the call does not nest at all.
    .{ .send = "def sum-to [n] { if $n == 0 { 0 } else { $n + (sum-to ($n - 1)) } }; sum-to 20", .expect = "210" },
    .{ .send = "sum-to 3000", .expect = "4501500" },
    .{ .send = "def tree [d] { if $d == 0 { 1 } else { [1, 2] | map { tree ($d - 1) } | reduce 0 { $acc + $it } } }; tree 10", .expect = "1024" },
    .{ .send = "def deep [n] { 1 + (deep ($n + 1)) }; deep 0", .expect = "which is as deep as this host lets them go" },
    .{ .send = "sum-to 3000", .expect = "4501500" },
    .{ .send = "def count [n, acc] { if $n == 0 { $acc } else { count ($n - 1) ($acc + 1) } }; count 50000 0", .expect = "50000" },
    // A file larger than a line may hold (2 MB), made a piece at a
    // time, cannot be read whole and can be walked: its lines are
    // counted, measured and searched in the memory one line takes.
    .{ .send = "for i in (range 0 40) { append data/big.txt ((range 0 1000 | map { \"line ${it} of a file that is larger than a line may hold\" } | join \"\\n\") + \"\\n\") }", .expect = "" },
    .{ .send = "((stat data/big.txt)?).size", .expect = "2195600" },
    .{ .send = "cat data/big.txt | type", .expect = "out of memory" },
    .{ .send = "(read-lines data/big.txt)? | len", .expect = "40000" },
    .{ .send = "(read-lines data/big.txt)? | reduce 0 { $acc + ($it | len) }", .expect = "2155600" },
    .{ .send = "(read-lines data/big.txt)? | filter { $it == \"line 999 of a file that is larger than a line may hold\" } | len", .expect = "40" },
    .{ .send = "let n = 0; for l in (read-lines data/big.txt)? { let n = $n + 1 }; $n", .expect = "40000" },
    .{ .send = "(read-lines data/big.txt)? | first 2 | join \"; \"", .expect = "line 0 of a file that is larger than a line may hold; line 1 of a file" },
    .{ .send = "match (read-lines data/none.txt) { err $e => $e; ok _ => \"found\" }", .expect = "not_found" },
    .{ .send = "rm data/big.txt", .expect = "" },
    .{ .send = "mkd\t", .expect = "mkdir", .raw = true },
    .{ .send = "\x03", .expect = "^C", .raw = true },
    // Tab completes the session's own names, bound on lines before (they
    // live in the interpreter, not in the line): a `let` after `$`, a
    // `def` where a command goes.
    .{ .send = "let lintdrill-total = 4242", .expect = "" },
    .{ .send = "def lintdrill-hello [] { \"hello from a def\" }", .expect = "" },
    .{ .send = "echo $lintdrill-t\t", .expect = "lintdrill-total", .raw = true },
    .{ .send = "\r", .expect = "4242", .raw = true },
    .{ .send = "lintdrill-he\t", .expect = "lintdrill-hello", .raw = true },
    .{ .send = "\r", .expect = "hello from a def", .raw = true },
    // Ctrl-R searches what was typed: words whole or letters in order,
    // the match on the prompt's line (this console answers no
    // question about its cursor); Ctrl-G leaves the line as it was,
    // Enter takes the match, and a second Enter runs it.
    .{ .send = "\x12s5 mshrn\x07", .expect = "search> s5 mshrn  ->  run mshrun data/s5.msh", .raw = true },
    .{ .send = "\x12s5 mshrn\r", .expect = "20" },
};

fn runShell(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk = try std.fmt.allocPrint(gpa, "{s}/{s}.img", .{ check_dir, spec.name });
    cwd.deleteFile(io, disk) catch {};
    try makeDisk(disk);
    // A fresh volume, then the same volume again: what was born on the
    // first boot must be restored on the second.
    if (!try runShellOnce(spec, bin, disk, 1, spec.extra, polls)) return false;
    if (spec.second_run_extra) |extra2| return runShellOnce(spec, bin, disk, 2, extra2, polls);
    return true;
}

/// The serial console: what is typed and what must come back, on the
/// machine's UART. The filesystem is the memory disk, so a file written
/// reads back; `ps` shows the two programs that make this a different
/// machine from the shell drill's.
const serial_script = [_]Step{
    .{ .send = "help", .expect = "commands" },
    .{ .send = "ps", .expect = "uart" },
    .{ .send = "ps", .expect = "ramblk" },
    .{ .send = "df", .expect = "encrypted:   true" },
    .{ .send = "mkdir data/serial", .expect = "" },
    .{ .send = "write data/serial/hi.txt \"typed on a serial line\"", .expect = "" },
    .{ .send = "cat data/serial/hi.txt", .expect = "typed on a serial line" },
    // The USB host controller's driver, asked by the shell: the
    // keyboard QEMU has on it, and nothing on the second controller
    // this machine does not have.
    .{ .send = "usb", .expect = "QEMU USB Keyboard" },
    // Its interface is a boot keyboard's, and the keyboards' driver,
    // started with this profile, has started it.
    .{ .send = "usb", .expect = "03/01/01" },
    // Every port as its register reads, and how the driver was woken.
    .{ .send = "usb-ports", .expect = "over_current" },
    .{ .send = "usb-tally", .expect = "port_events" },
    // An update server set at the console before the desktop's Software
    // Update existed is in the console's own file and nowhere else. The
    // step that keeps the system's settings carries it to where the
    // window reads it (it runs at every start; here it is run by hand),
    // and leaves alone one that is already there.
    .{ .send = "write conf/update.msh \"{ server: \\\"http://carried.test:8642\\\" }\"", .expect = "" },
    .{ .send = "run apply | where name == update", .expect = "carried" },
    .{ .send = "cat conf/app/update.msh", .expect = "http://carried.test:8642" },
    .{ .send = "write conf/update.msh \"{ server: \\\"http://other.test:1\\\" }\"", .expect = "" },
    .{ .send = "run apply | len", .expect = "" },
    .{ .send = "cat conf/app/update.msh", .expect = "http://carried.test:8642" },
};

/// The serial-console drill: QEMU's serial port is a TCP chardev that
/// also logs to the drill's log file, so the kernel's log is watched as
/// ever while this types on the same line msh answers on.
/// The serial row, three boots:
///   1. as the unit files stand, no partition named: the system on the
///      memory disk, the whole console script;
///   2. `root=` naming a partition of a GPT disk, nobody else to type:
///      the key service asks for a new passphrase twice on the serial
///      line, and the system comes up on that partition;
///   3. the same disk: a wrong passphrase is refused, the right one
///      opens the volume made in 2.
fn runSerial(spec: Spec, bin: []const u8, polls: *u64) !bool {
    if (!try runSerialOnce(spec, bin, polls, 1, spec.append, null, .script)) return false;
    const disk = try std.fmt.allocPrint(gpa, "{s}/{s}.img", .{ check_dir, spec.name });
    try makeSysvolDisk(disk);
    const rooted = try std.fmt.allocPrint(gpa, "{s} root={s}", .{ spec.append.?, sysvol_root });
    if (!try runSerialOnce(spec, bin, polls, 2, rooted, disk, .new_passphrase)) return false;
    return runSerialOnce(spec, bin, polls, 3, rooted, disk, .passphrase);
}

const serial_passphrase = "typed at the console";

fn runSerialOnce(spec: Spec, bin: []const u8, polls: *u64, run_no: u32, append: ?[]const u8, disk: ?[]const u8, what: enum { script, new_passphrase, passphrase }) !bool {
    const log_path = try std.fmt.allocPrint(gpa, "{s}/{s}-{d}.log", .{ check_dir, spec.name, run_no });
    cwd.deleteFile(io, log_path) catch {};

    var args: std.ArrayList([]const u8) = .empty;
    try appendBase(&args, log_path, bin, spec.name, append);
    for (args.items, 0..) |a, i| {
        if (std.mem.eql(u8, a, "-serial")) args.items[i + 1] = "chardev:s0";
    }
    try args.appendSlice(gpa, &.{
        "-chardev", try std.fmt.allocPrint(gpa, "socket,id=s0,host=127.0.0.1,port={d},server=on,wait=off,logfile={s}", .{ shellPort(), log_path }),
    });
    if (disk) |d| try appendDisk(&args, d);
    try args.appendSlice(gpa, &.{ "-device", "qemu-xhci,id=xhci", "-device", "usb-kbd,bus=xhci.0" });

    const child = try startQemu(args.items);
    defer child.kill(io);

    var fd: ?Io.net.Stream = null;
    for (0..50) |_| {
        fd = tcpConnect(shellPort()) catch {
            if (machinesGone()) break;
            sleepMs(100);
            polls.* += 1;
            continue;
        };
        break;
    }
    const sock = fd orelse {
        reportFailure(spec.name, "serial socket never accepted", log_path);
        return false;
    };
    var tap = try gpa.create(ConsoleTap);
    tap.* = .{ .stream = sock };
    const th = try std.Thread.spawn(.{}, ConsoleTap.readerLoop, .{tap});
    th.detach();

    // The passphrase, asked for before anything that needs the volume.
    // Each step waits for the console to say something; one with a
    // `send` then types that line.
    const Typed = struct { expect: []const u8, send: ?[]const u8 = null };
    const typed: []const Typed = switch (what) {
        .script => &.{},
        .new_passphrase => &.{
            // An empty one and a pair that differ are turned away first.
            .{ .expect = "New passphrase: ", .send = "" },
            .{ .expect = "Again: ", .send = "" },
            .{ .expect = "A passphrase cannot be empty." },
            .{ .expect = "New passphrase: ", .send = "one thing" },
            .{ .expect = "Again: ", .send = "another" },
            .{ .expect = "Those were not the same." },
            .{ .expect = "New passphrase: ", .send = serial_passphrase },
            .{ .expect = "Again: ", .send = serial_passphrase },
        },
        .passphrase => &.{
            .{ .expect = "Passphrase for the system volume: ", .send = "not the passphrase" },
            .{ .expect = "That passphrase does not open the volume." },
            .{ .expect = "Passphrase for the system volume: ", .send = serial_passphrase },
        },
    };
    for (typed) |step| {
        if (!waitFor(tap, step.expect, 600, polls)) {
            std.debug.print("[FAIL] {s}: boot {d}: the console never said '{s}'\n", .{ spec.name, run_no, step.expect });
            tap.dumpRecent();
            reportFailure(spec.name, "the passphrase prompt did not go as expected", log_path);
            return false;
        }
        const line = step.send orelse continue;
        tap.clear();
        sockSend(sock, line);
        sockSend(sock, "\r");
    }

    // The console's front door: someone who is not an administrator
    // (bob), a wrong passphrase, then alice.
    const door = [_]Typed{
        .{ .expect = "administrator: ", .send = "bob" },
        .{ .expect = "that account's passphrase: ", .send = "bob-pass" },
        .{ .expect = "Not signed in." },
        .{ .expect = "administrator: ", .send = "alice" },
        .{ .expect = "that account's passphrase: ", .send = "not alice's" },
        .{ .expect = "Not signed in." },
        .{ .expect = "administrator: ", .send = "alice" },
        .{ .expect = "that account's passphrase: ", .send = "alice-pass" },
    };
    for (door[if (what == .script) 0 else 6..]) |step| {
        if (!waitFor(tap, step.expect, 600, polls)) {
            std.debug.print("[FAIL] {s}: boot {d}: the console never said '{s}'\n", .{ spec.name, run_no, step.expect });
            tap.dumpRecent();
            reportFailure(spec.name, "the console's sign-in did not go as expected", log_path);
            return false;
        }
        const line = step.send orelse continue;
        tap.clear();
        sockSend(sock, line);
        sockSend(sock, "\r");
    }

    if (!waitFor(tap, "Welcome to moss", 600, polls) or !waitFor(tap, "msh> ", 300, polls)) {
        reportFailure(spec.name, "no startup banner / shell prompt on the serial line", log_path);
        return false;
    }
    if (what == .script) for (&serial_script) |step| {
        tap.clear();
        sockSend(sock, step.send);
        sockSend(sock, "\r");
        const got = step.expect.len == 0 or waitFor(tap, step.expect, 300, polls);
        if (!(got and waitFor(tap, "msh> ", 300, polls))) {
            std.debug.print("[FAIL] {s}: serial step '{s}' missing '{s}'\n", .{ spec.name, step.send, step.expect });
            tap.dumpRecent();
            reportFailure(spec.name, "serial script step failed", log_path);
            return false;
        }
    };
    tap.clear();
    sockSend(sock, "exit\r");

    const want: ?[]const u8 = switch (what) {
        .script => spec.extra,
        .new_passphrase => "sysvol: a new key record written",
        .passphrase => "fssvc: existing mossfs found (encrypted, key verified)",
    };
    const verdict = watch(log_path, spec, want, polls);
    if (!verdict.ok) reportFailure(spec.name, verdict.why, log_path);
    // The log's times on the serial line: the kernel stamps UTC, and the
    // console's driver writes them marked Z until the shell tells it the
    // system's default zone (the drills': America/Chicago), then in that
    // zone, after a line that says so. Before 2026-12-11 they were UTC
    // and unmarked on a machine set to Chicago.
    if (verdict.ok) {
        const text = cwd.readFileAlloc(io, log_path, gpa, .limited(64 << 20)) catch "";
        for ([_][2][]const u8{
            .{ "the log's times are UTC (marked Z) until", "the console's driver did not say its times start in UTC" },
            .{ "Z [", "no time on the console was marked as UTC before the zone was known" },
            .{ "msh: the console's log times are America/Chicago (the system default)", "the serial shell did not tell the console the system's zone" },
            .{ "[log times are America/Chicago (UTC-0", "the console never said it writes the log's times in the system's zone" },
        }) |w| if (std.mem.indexOf(u8, text, w[0]) == null) {
            reportFailure(spec.name, w[1], log_path);
            return false;
        };
    }
    // Never the archive's passphrase on a boot that did not ask for it.
    if (verdict.ok) {
        const text = cwd.readFileAlloc(io, log_path, gpa, .limited(64 << 20)) catch "";
        if (std.mem.indexOf(u8, text, "sysvol: UNATTENDED") != null) {
            reportFailure(spec.name, "the key service used the archive's passphrase on an attended boot", log_path);
            return false;
        }
    }
    return verdict.ok;
}

fn runShellOnce(spec: Spec, bin: []const u8, disk: []const u8, run_no: u32, extra: ?[]const u8, polls: *u64) !bool {
    const log_path = try std.fmt.allocPrint(gpa, "{s}/{s}-{d}.log", .{ check_dir, spec.name, run_no });
    cwd.deleteFile(io, log_path) catch {};

    var args: std.ArrayList([]const u8) = .empty;
    try appendBase(&args, log_path, bin, spec.name, null);
    try appendDisk(&args, disk);
    try args.appendSlice(gpa, &.{
        "-device",  "virtio-serial-pci,disable-legacy=on,iommu_platform=on",
        "-chardev", try std.fmt.allocPrint(gpa, "socket,id=c0,host=127.0.0.1,port={d},server=on,wait=off", .{shellPort()}),
        "-device",  "virtconsole,chardev=c0",
        "-netdev",  "user,id=un0",
        "-device",  "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=un0",
    });

    const child = try startQemu(args.items);
    defer child.kill(io);

    // Connect (QEMU binds the chardev at startup).
    var fd: ?Io.net.Stream = null;
    for (0..50) |_| {
        fd = tcpConnect(shellPort()) catch {
            if (machinesGone()) break;
            sleepMs(100);
            polls.* += 1;
            continue;
        };
        break;
    }
    const sock = fd orelse {
        reportFailure(spec.name, "console socket never accepted", log_path);
        return false;
    };
    var tap = try gpa.create(ConsoleTap);
    tap.* = .{ .stream = sock };
    const th = try std.Thread.spawn(.{}, ConsoleTap.readerLoop, .{tap});
    th.detach();

    // The startup script prints the motd before the first prompt.
    sockSend(sock, "\r");
    if (!waitFor(tap, "Welcome to moss", 300, polls) or !waitFor(tap, "msh> ", 300, polls)) {
        reportFailure(spec.name, "no startup banner / shell prompt", log_path);
        return false;
    }
    // The second boot of the same volume: what was typed in the first
    // is this shell's history too (state/msh.history), before a line
    // is typed here.
    if (run_no == 2) {
        tap.clear();
        sockSend(sock, "\x12smoke hi write\x07");
        if (!(waitFor(tap, "  ->  write data/smoke/hi.txt", 300, polls) and waitFor(tap, "msh> ", 300, polls))) {
            tap.dumpRecent();
            reportFailure(spec.name, "the first boot's history was not this shell's on the second", log_path);
            return false;
        }
        // And the last line of all, typed as the system went down:
        // nothing but the shutdown itself could have committed it.
        tap.clear();
        sockSend(sock, "\x12exit\x07");
        if (!(waitFor(tap, "search> exit  ->  exit", 300, polls) and waitFor(tap, "msh> ", 300, polls))) {
            tap.dumpRecent();
            reportFailure(spec.name, "the line typed as the first boot went down was not kept", log_path);
            return false;
        }
    }
    for (&shell_script) |step| {
        tap.clear();
        sockSend(sock, step.send);
        if (!step.raw) sockSend(sock, "\r");
        const got = step.expect.len == 0 or waitFor(tap, step.expect, 300, polls);
        if (!(got and (step.running or waitFor(tap, "msh> ", 300, polls)))) {
            std.debug.print("[FAIL] {s}: console step '{s}' missing '{s}'\n", .{ spec.name, step.send, step.expect });
            tap.dumpRecent();
            tap.save(std.fmt.allocPrint(gpa, "{s}/{s}-console.log", .{ check_dir, spec.name }) catch "console.log");
            reportFailure(spec.name, "console script step failed", log_path);
            return false;
        }
    }
    tap.clear();
    sockSend(sock, "exit\r");

    const verdict = watch(log_path, spec, extra, polls);
    if (!verdict.ok) reportFailure(spec.name, verdict.why, log_path);
    return verdict.ok;
}

/// The multi-user drill: two virtio-console devices on two TCP chardevs,
/// two users logging in at once, each in its own session — an init
/// instance with msh holding the user's home as its whole filesystem.
/// Steps name their console; a step's `expect` must appear, then the
/// prompt it names (the login prompt, or msh's).
const LoginStep = struct { con: u8, send: []const u8, expect: []const u8, prompt: []const u8 = "msh> " };

const login_prompt = "moss login: ";

const login_script = [_]LoginStep{
    // Alice, wrong passphrase first, then in.
    .{ .con = 0, .send = "alice", .expect = "passphrase: ", .prompt = "" },
    .{ .con = 0, .send = "wrong-pass", .expect = "login refused", .prompt = login_prompt },
    .{ .con = 0, .send = "alice", .expect = "passphrase: ", .prompt = "" },
    .{ .con = 0, .send = "alice-pass", .expect = "moss shell" },
    // Bob, on the other console, while alice is in.
    .{ .con = 1, .send = "bob", .expect = "passphrase: ", .prompt = "" },
    .{ .con = 1, .send = "bob-pass", .expect = "moss shell" },
    // Each works in a home that is its whole filesystem.
    .{ .con = 0, .send = "mkdir notes; write notes/a.txt \"alice was here\"", .expect = "" },
    .{ .con = 1, .send = "write b.txt \"bob was here\"", .expect = "" },
    .{ .con = 0, .send = "ls? | get name", .expect = "notes" },
    // A session's shell has the documentation too, through the view
    // its session manager forwards: nothing else of the archive.
    .{ .con = 0, .send = "help ipc", .expect = "the survivor is told, every time" },
    // The machine's power is an administrator's: bob is not one, is
    // told no, and his session goes on.
    .{ .con = 1, .send = "power restart", .expect = "false" },
    .{ .con = 1, .send = "echo still here", .expect = "still here" },
    .{ .con = 1, .send = "ls? | get name", .expect = "b.txt" },
    .{ .con = 0, .send = "ls? | where name == notes | len", .expect = "1" },
    .{ .con = 1, .send = "ls? | where name == b.txt | len", .expect = "1" },
    .{ .con = 0, .send = "ls? | where name == b.txt | len", .expect = "0" },
    .{ .con = 0, .send = "df", .expect = "encrypted:   true" },
    .{ .con = 0, .send = "cat ../b.txt", .expect = "err bad_path" },
    .{ .con = 1, .send = "cat notes/a.txt", .expect = "err not_found" },
    // Both shells alive at once, seen from either.
    .{ .con = 0, .send = "ps | where name == shell | len", .expect = "2" },
    .{ .con = 1, .send = "nodes", .expect = "error" },
    // Sharing: alice offers her notes to bob read-only; bob lists the
    // offer, accepts it, reads through it, cannot write through it;
    // alice withdraws it and bob's next read fails.
    .{ .con = 0, .send = "share notes shared bob", .expect = "" },
    .{ .con = 0, .send = "share notes shared bob", .expect = "err exists" },
    .{ .con = 1, .send = "shares | get name", .expect = "shared" },
    .{ .con = 1, .send = "cat @shared/a.txt", .expect = "error" },
    .{ .con = 1, .send = "accept-share shared", .expect = "" },
    .{ .con = 1, .send = "cat @shared/a.txt", .expect = "alice was here" },
    .{ .con = 1, .send = "ls @shared? | get name", .expect = "a.txt" },
    .{ .con = 1, .send = "write @shared/x.txt \"no\"", .expect = "err denied" },
    .{ .con = 1, .send = "shares | where accepted == true | len", .expect = "1" },
    .{ .con = 0, .send = "unshare shared", .expect = "" },
    .{ .con = 1, .send = "cat @shared/a.txt", .expect = "err bad_fd" },
    .{ .con = 1, .send = "shares | len", .expect = "0" },
    // A share stands: alice offers again and leaves; the offer is gone
    // with her session and back the moment she is, for bob to accept.
    .{ .con = 0, .send = "share notes shared bob", .expect = "" },
    .{ .con = 1, .send = "shares | get path", .expect = "notes" },
    // A passphrase is the user's to change: the old one proves the right,
    // the new one opens the same home at the next login (the identity
    // keys the volume, not the passphrase). Folded into the logout just
    // below, so the drill gains no extra login cycle on this seat.
    .{ .con = 0, .send = "passwd wrong-pass alice-new", .expect = "err denied" },
    .{ .con = 0, .send = "passwd alice-pass alice-new", .expect = "" },
    // Alice leaves; her session is torn down and the seat is free again.
    .{ .con = 0, .send = "exit", .expect = "bye", .prompt = login_prompt },
    .{ .con = 1, .send = "shares | len", .expect = "0" },
    .{ .con = 0, .send = "alice", .expect = "passphrase: ", .prompt = "" },
    .{ .con = 0, .send = "alice-new", .expect = "moss shell" },
    .{ .con = 0, .send = "cat notes/a.txt", .expect = "alice was here" },
    .{ .con = 1, .send = "shares | get name", .expect = "shared" },
    .{ .con = 1, .send = "accept-share shared", .expect = "" },
    .{ .con = 1, .send = "cat @shared/a.txt", .expect = "alice was here" },
    .{ .con = 0, .send = "unshare shared", .expect = "" },
    .{ .con = 1, .send = "shares | len", .expect = "0" },
    // Programs: the system store serves a session; `install` copies one
    // into the home's own store, which `run` then finds first.
    .{ .con = 0, .send = "run ps? | where name == shell | get name", .expect = "shell" },
    .{ .con = 0, .send = "ls img? | len", .expect = "0" },
    .{ .con = 0, .send = "install ps", .expect = "installed ps into your store" },
    .{ .con = 0, .send = "ls img? | get name", .expect = "ps.msh" },
    .{ .con = 0, .send = "run ps? | where name == shell | len", .expect = "2" },
    .{ .con = 1, .send = "ps | where name == shell | len", .expect = "2" },
    // A module from the system store, then installed into the home's own.
    .{ .con = 1, .send = "let m = (use math); [2, 3] | $m.sum", .expect = "5" },
    .{ .con = 1, .send = "install math", .expect = "installed math into your store" },
    .{ .con = 1, .send = "ls img? | where name == math.msh | len", .expect = "1" },
    // Users and the room they have. A home with no limit of its own is
    // as large as the volume it is on (the drill's disk is 64 MB; every
    // home was 8 MB whatever the disk until 2026-12-10). An
    // administrator makes a user with a limit, which is the size the
    // home is made at; raises it, and the home grows when it is next
    // opened, keeping what it held. Nobody else may do either.
    .{ .con = 0, .send = "(df).total_kb > 16384", .expect = "true" },
    .{ .con = 1, .send = "user-add mallory mallory-pass", .expect = "err denied" },
    .{ .con = 0, .send = "user-add carol carol-pass { disk: 16mb }", .expect = "" },
    .{ .con = 0, .send = "user-add carol other-pass", .expect = "err exists" },
    .{ .con = 0, .send = "exit", .expect = "bye", .prompt = login_prompt },
    .{ .con = 0, .send = "carol", .expect = "passphrase: ", .prompt = "" },
    .{ .con = 0, .send = "carol-pass", .expect = "moss shell" },
    .{ .con = 0, .send = "(df).total_kb", .expect = "16384" },
    .{ .con = 0, .send = "write kept.txt \"carol was here\"", .expect = "" },
    .{ .con = 0, .send = "user-limit carol 24mb", .expect = "err denied" },
    .{ .con = 0, .send = "exit", .expect = "bye", .prompt = login_prompt },
    .{ .con = 0, .send = "alice", .expect = "passphrase: ", .prompt = "" },
    .{ .con = 0, .send = "alice-new", .expect = "moss shell" },
    .{ .con = 0, .send = "user-limit nobody 24mb", .expect = "err not_found" },
    .{ .con = 0, .send = "user-limit carol 24mb", .expect = "" },
    .{ .con = 0, .send = "exit", .expect = "bye", .prompt = login_prompt },
    .{ .con = 0, .send = "carol", .expect = "passphrase: ", .prompt = "" },
    .{ .con = 0, .send = "carol-pass", .expect = "moss shell" },
    .{ .con = 0, .send = "(df).total_kb", .expect = "24576" },
    .{ .con = 0, .send = "cat kept.txt", .expect = "carol was here" },
    .{ .con = 0, .send = "exit", .expect = "bye", .prompt = login_prompt },
    // The machine goes down under bob. He writes a file and stays
    // signed in; alice, an administrator, turns the machine off the
    // moment after. Init asks the users service to commit open homes
    // before the system volume and the power: bob's is one.
    .{ .con = 0, .send = "alice", .expect = "passphrase: ", .prompt = "" },
    .{ .con = 0, .send = "alice-new", .expect = "moss shell" },
    // The accounts, from an administrator's shell and from one that
    // is not. A machine keeps an administrator; nobody removes
    // themselves or someone who is signed in; a removed user is gone.
    // Arithmetic that is right, at a prompt.
    .{ .con = 1, .send = "(calc \"0.1 + 0.2\")?.text", .expect = "0.3" },
    .{ .con = 1, .send = "(calc \"1/3*3 + 1e20 - 1e20\")?.text", .expect = "1" },
    .{ .con = 1, .send = "(calc \"2/3\" 8)?.text", .expect = "0.(6)" },
    .{ .con = 1, .send = "(calc \"sqrt(2)*sqrt(8) + sin(pi/6)\")?.text", .expect = "4.5" },
    .{ .con = 1, .send = "(calc \"pi\" 12)?.text", .expect = "3.14159265358" },
    .{ .con = 1, .send = "match (calc \"ln(-1)\") { ok $a => $a.text; err $r => $r.why }", .expect = "not_real" },
    // Exact numbers in a script: the same arithmetic, as values.
    .{ .con = 1, .send = "(exact \"0.1\") + (exact \"0.2\") == (exact \"0.3\")", .expect = "true" },
    .{ .con = 1, .send = "let s = (exact 0); for i in (range 0 1000) { let s = $s + (exact \"0.1\") }; \"tenths=\" + (str $s) + \";\"", .expect = "tenths=100;" },
    .{ .con = 1, .send = "\"third=\" + (str ((exact \"1\") / 3))", .expect = "third=0.(3)" },
    .{ .con = 1, .send = "\"sin=\" + (str (exact-sin (exact \"pi/6\"))) + \" root=\" + (str ((exact-sqrt 2) * (exact-sqrt 8)))", .expect = "sin=0.5 root=4" },
    .{ .con = 1, .send = "\"kind=\" + (exact 2 | type)", .expect = "kind=exact" },
    .{ .con = 1, .send = "exact 0.1", .expect = "a float is not exact" },
    .{ .con = 0, .send = "user-list | len", .expect = "3" },
    .{ .con = 1, .send = "user-list | get name", .expect = "bob" },
    .{ .con = 1, .send = "user-list | len", .expect = "1" },
    .{ .con = 1, .send = "user-remove carol", .expect = "err denied" },
    .{ .con = 0, .send = "user-admin carol true", .expect = "" },
    .{ .con = 0, .send = "user-list | where admin == true | len", .expect = "2" },
    .{ .con = 0, .send = "user-admin carol false", .expect = "" },
    .{ .con = 0, .send = "user-admin alice false", .expect = "err last_admin" },
    .{ .con = 0, .send = "user-remove alice", .expect = "err yourself" },
    .{ .con = 0, .send = "user-remove bob", .expect = "err signed_in" },
    .{ .con = 0, .send = "user-list | where name == carol | get disk", .expect = "25165824" },
    .{ .con = 0, .send = "user-remove carol", .expect = "" },
    .{ .con = 0, .send = "user-list | len", .expect = "2" },
    .{ .con = 1, .send = "write late.txt \"written as the power went\"", .expect = "" },
    .{ .con = 0, .send = "power shutdown", .expect = "", .prompt = "" },
};

fn runLogin(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk = try std.fmt.allocPrint(gpa, "{s}/{s}.img", .{ check_dir, spec.name });
    cwd.deleteFile(io, disk) catch {};
    try makeDisk(disk);
    const log_path = try std.fmt.allocPrint(gpa, "{s}/{s}-1.log", .{ check_dir, spec.name });
    cwd.deleteFile(io, log_path) catch {};

    const ports = [2]u16{ shellPort() + 1, shellPort() + 2 };
    var args: std.ArrayList([]const u8) = .empty;
    try appendBase(&args, log_path, bin, spec.name, spec.append);
    try appendDisk(&args, disk);
    for (ports, 0..) |port, i| {
        try args.appendSlice(gpa, &.{
            "-device",  "virtio-serial-pci,disable-legacy=on,iommu_platform=on",
            // wait=on: the machine starts once both are listened to.
            "-chardev", try std.fmt.allocPrint(gpa, "socket,id=c{d},host=127.0.0.1,port={d},server=on,wait=on", .{ i, port }),
            "-device",  try std.fmt.allocPrint(gpa, "virtconsole,chardev=c{d}", .{i}),
        });
    }
    const child = try startQemu(args.items);
    defer child.kill(io);

    var taps: [2]*ConsoleTap = undefined;
    for (ports, 0..) |port, i| taps[i] = (try listenConsole(spec, port, log_path, polls)) orelse return false;
    for (taps) |tap| {
        if (!waitFor(tap, login_prompt, 600, polls)) {
            reportFailure(spec.name, "no login prompt", log_path);
            return false;
        }
    }
    for (&login_script) |step| {
        const tap = taps[step.con];
        tap.clear();
        sockSend(tap.stream, step.send);
        sockSend(tap.stream, "\r");
        const got = step.expect.len == 0 or waitFor(tap, step.expect, 600, polls);
        const prompted = step.prompt.len == 0 or waitFor(tap, step.prompt, 600, polls);
        if (!(got and prompted)) {
            std.debug.print("[FAIL] {s}: console {d} step '{s}' missing '{s}' / '{s}'\n", .{ spec.name, step.con, step.send, step.expect, step.prompt });
            tap.dumpRecent();
            tap.save(std.fmt.allocPrint(gpa, "{s}/{s}-console{d}.log", .{ check_dir, spec.name, step.con }) catch "console.log");
            reportFailure(spec.name, "login script step failed", log_path);
            return false;
        }
    }
    const verdict = watch(log_path, spec, spec.extra, polls);
    if (!verdict.ok) reportFailure(spec.name, verdict.why, log_path);
    return verdict.ok;
}

/// The fabric-login drill: node 1 (a disk, the users applied, its
/// session manager published to the pool) and node 2 (a fresh disk, a
/// console, no records) on one segment; alice logs in on node 2 and her
/// record comes from node 1 over the wire. Node 2's log carries the
/// verdict; node 1 is stopped when it is in.
/// After `expect`, `prompt` must appear before the next line is typed
/// (a line typed while the shell is busy is lost).
const FloginStep = struct { send: []const u8, expect: []const u8, prompt: []const u8 = "msh> " };
/// Boot 1: alice, whose record and home live on node 1, logs in on node
/// 2 — the record is fetched, the home is leased and mounted through
/// the fabric — and writes a file. Boot 2: node 2's disk is wiped first,
/// and the file is still there: it lives on node 1.
const flogin_script = [_]FloginStep{
    .{ .send = "alice", .expect = "passphrase: ", .prompt = "" },
    .{ .send = "alice-pass", .expect = "moss shell" },
    .{ .send = "df", .expect = "encrypted:   true" },
    .{ .send = "ls? | len", .expect = "5" },
    .{ .send = "write hello.txt \"born on node 2\"", .expect = "" },
    .{ .send = "cat hello.txt", .expect = "born on node 2" },
    // The remote home's speed, measured: 64 KB written, then read back.
    .{ .send = "let big = (range 0 6400 | map { \"0123456789\" } | join \"\")", .expect = "" },
    .{ .send = "let t = (now); write big.txt $big; let d = ((now) - $t); echo \"remote home: 64 KB written in ${d} ms\"", .expect = "remote home: 64 KB written in" },
    .{ .send = "let t = (now); let n = (cat big.txt? | len); let d = ((now) - $t); echo \"remote home: 64 KB read in ${d} ms (${n} bytes)\"", .expect = "remote home: 64 KB read in" },
    .{ .send = "exit", .expect = "bye", .prompt = "" },
};
const flogin_script2 = [_]FloginStep{
    .{ .send = "alice", .expect = "passphrase: ", .prompt = "" },
    .{ .send = "alice-pass", .expect = "moss shell" },
    .{ .send = "cat hello.txt", .expect = "born on node 2" },
    .{ .send = "let t = (now); let n = (cat big.txt? | len); let d = ((now) - $t); echo \"remote home: 64 KB read cold in ${d} ms (${n} bytes)\"", .expect = "remote home: 64 KB read cold in" },
    .{ .send = "exit", .expect = "bye", .prompt = "" },
};

/// The fabric GUI drill: two nodes. Node 1 is a fabric host (the proven
/// `flogin` node, which accepts remote stages); node 2 boots the `fabgui`
/// profile — a fabric client with a display, running a GUI whose app lives
/// on node 1. The app's update+view run over the wire (only the view tree
/// and the events cross); node 2 renders and drives. We wait for node 2's
/// window (it opens only once the fabric has joined node 1 and the initial
/// remote view has come back), press increment twice and quit over QMP,
/// and require node 2 to report the count it got back from the remote app.
fn runFabGui(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.img", .{ check_dir, spec.name });
    const disk2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.img", .{ check_dir, spec.name });
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.log", .{ check_dir, spec.name });
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.log", .{ check_dir, spec.name });
    for ([_][]const u8{ disk1, disk2, log1, log2 }) |f| cwd.deleteFile(io, f) catch {};
    try makeDisk(disk1);
    try makeDisk(disk2);

    // Node 1: the fabric host on the hub, listening for node 2.
    var args1: std.ArrayList([]const u8) = .empty;
    try appendBase(&args1, log1, bin, "fabgui-node1", "profile=flogin node=1");
    try appendDisk(&args1, disk1);
    try args1.appendSlice(gpa, &.{
        "-netdev", "hubport,id=h1,hubid=0",
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s2,listen=127.0.0.1:{d}", .{floginPort()}),
        "-netdev", "hubport,id=h2,hubid=0,netdev=s2",
    });
    const c1 = try startQemu(args1.items);
    defer c1.kill(io);
    sleepMs(1000);

    // Node 2: the viewer — a fabric client with the graphical devices and
    // QMP to drive it. Its GUI app runs on node 1 (`node: 1`).
    var args2: std.ArrayList([]const u8) = .empty;
    try appendBase(&args2, log2, bin, "fabgui-node2", "profile=fabgui node=2");
    try appendDisk(&args2, disk2);
    try args2.appendSlice(gpa, &.{
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=n0,connect=127.0.0.1:{d}", .{floginPort()}),
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
        "-device", gpuDevice(),
        "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
        "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
    });
    const c2 = try startQemu(args2.items);
    defer c2.kill(io);

    // The window opens only after node 2 joins the fabric and the first
    // view comes back from node 1 — so this proves the remote path is live.
    if (!try waitLogN(log2, "gui: ready", 1, "the fabric GUI never rendered (node 1 unreachable, or the join failed)", spec, polls)) return false;

    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log2);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // Focus starts on "increment": fire it twice (each event round-trips to
    // node 1 and comes back with the new count in the view), Tab to "quit",
    // and fire it — the final state (count 2) comes back from the remote.
    _ = q.sendKey("ret");
    sleepMs(300);
    _ = q.sendKey("ret");
    sleepMs(300);
    _ = q.sendKey("tab");
    sleepMs(200);
    _ = q.sendKey("ret");

    const verdict = watch(log2, spec, spec.extra, polls);
    if (!verdict.ok) {
        reportFailure(spec.name, verdict.why, log2);
        return false;
    }
    return true;
}

/// The networked file-explorer drill: two nodes. Node 1 (profile
/// `browsehost`) is the fabric seed serving its files under the name
/// "browse"; node 2 (profile `netbrowse`) boots the two-pane explorer with
/// the graphical devices and a fabric cap. We wait for node 2's window,
/// click the one peer in its Network sidebar (node 1), and close — the
/// explorer re-lists that node over the fabric on the way out and reports
/// the node it browsed and the row count, so a non-empty listing from
/// node=1 proves the whole remote path.
/// The guest-node drill (`nodevm`): the Nodes app on one machine starts
/// a guest node — init starts the VMM, the guest boots a moss kernel and
/// joins the fabric as node 2 — then checks it over the fabric and stops
/// it. The table goes from one row to two and the guest section flips.
fn nodevmDrive(spec: Spec, log_path: []const u8, polls: *u64) !bool {
    if (!try waitLogN(log_path, "gui: ready", 1, "the Nodes app never came up", spec, polls)) return false;
    if (!try waitLogN(log_path, "nodes: members=1 up=1", 1, "the table never listed this machine", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/nodevm-alone.ppm");
    const start = widgetCenter(readLog(log_path), "start") orelse return sfail(spec, log_path, "no Start button was logged");
    if (!clickScanout(&q, start[0], start[1])) return sfail(spec, log_path, "click Start");
    if (!try waitLogN(log_path, "machine: launch vmnode ok=true", 1, "init did not start the guest node's VMM", spec, polls)) return false;
    if (!try waitLogN(log_path, "init: started unit vmnode", 1, "the VMM never came up", spec, polls)) return false;
    // The guest boots a whole moss (its lines come through the VMM as
    // `guest| …`) and joins: the membership goes to two.
    if (!try waitLogN(log_path, "nodes: members=2 up=2", 1, "the guest never joined the fabric", spec, polls)) return false;
    const g = waitListGeom(spec, log_path, polls, "nodes") orelse return sfail(spec, log_path, "the table's geometry was never logged");
    sleepMs(500);
    _ = q.screendump(check_dir ++ "/nodevm-joined.ppm");
    const row = nodeRow(readLog(log_path), "2") orelse return sfail(spec, log_path, "the table never said which row is node 2");
    if (!clickScanout(&q, g[0], g[1] + g[2] * row + g[2] / 2)) return sfail(spec, log_path, "select node 2");
    sleepMs(400);
    // Waited for: the button comes with the selection's redraw, which a
    // fixed sleep twice did not outlast on a loaded host (2026-12-15).
    if (!try waitLogN(log_path, "gui: widget check at", 1, "the Check button never appeared", spec, polls)) return false;
    const check = widgetCenter(readLog(log_path), "check") orelse return sfail(spec, log_path, "no Check button was logged");
    if (!clickScanout(&q, check[0], check[1])) return sfail(spec, log_path, "click Check");
    if (!try waitLogN(log_path, "fab: remote node=2 ok=true", 1, "the guest did not answer the check", spec, polls)) return false;
    sleepMs(600);
    _ = q.screendump(check_dir ++ "/nodevm-checked.ppm");
    const stop = widgetCenter(readLog(log_path), "stop") orelse return sfail(spec, log_path, "no Stop button was logged");
    if (!clickScanout(&q, stop[0], stop[1])) return sfail(spec, log_path, "click Stop");
    if (!try waitLogN(log_path, "machine: stop vmnode ok=true", 1, "the guest node was not stopped", spec, polls)) return false;
    if (!try waitLogN(log_path, "init: stopped by request: vmnode", 1, "init did not stop the VMM", spec, polls)) return false;
    sleepMs(800);
    if (!q.chord("meta_l", "w")) return sfail(spec, log_path, "close Nodes");
    return try waitLogN(log_path, "nodes: closed", 1, "Nodes did not close", spec, polls);
}

/// The row index the Nodes table gave node `node` ("nodes: row N
/// node=M"), from the last membership change.
fn nodeRow(content: []const u8, node: []const u8) ?u32 {
    var kb: [32]u8 = undefined;
    const suffix = std.fmt.bufPrint(&kb, " node={s}", .{node}) catch return null;
    var at = content.len;
    while (std.mem.lastIndexOf(u8, content[0..at], "nodes: row ")) |i| {
        const eol = std.mem.indexOfScalarPos(u8, content, i, '\n') orelse content.len;
        const line = std.mem.trimEnd(u8, content[i..eol], "\r");
        if (std.mem.endsWith(u8, line, suffix)) return parseAfter(line, "nodes: row ");
        at = i;
    }
    return null;
}

/// The Nodes drill: two machines on one fabric. Node 1 is the seed;
/// node 2 runs the Nodes app, which must list both (itself and the
/// peer), and Check must run a stage on node 1 over the fabric.
fn runNodes(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.img", .{ check_dir, spec.name });
    const disk2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.img", .{ check_dir, spec.name });
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.log", .{ check_dir, spec.name });
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.log", .{ check_dir, spec.name });
    for ([_][]const u8{ disk1, disk2, log1, log2 }) |f| cwd.deleteFile(io, f) catch {};
    try makeDisk(disk1);
    try makeDisk(disk2);

    // Node 1: the fabric seed, with a browse service so it has something
    // to be (the Nodes app only needs it to answer).
    var args1: std.ArrayList([]const u8) = .empty;
    try appendBase(&args1, log1, bin, "nodes-node1", "profile=browsehost node=1");
    try appendDisk(&args1, disk1);
    try args1.appendSlice(gpa, &.{
        "-netdev", "hubport,id=h1,hubid=0",
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s2,listen=127.0.0.1:{d}", .{floginPort()}),
        "-netdev", "hubport,id=h2,hubid=0,netdev=s2",
    });
    const c1 = try startQemu(args1.items);
    defer c1.kill(io);
    sleepMs(1000);

    // Node 2: the Nodes app, with the graphical devices and QMP.
    var args2: std.ArrayList([]const u8) = .empty;
    try appendBase(&args2, log2, bin, "nodes-node2", "profile=nodes node=2");
    try appendDisk(&args2, disk2);
    try args2.appendSlice(gpa, &.{
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=n0,connect=127.0.0.1:{d}", .{floginPort()}),
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
        "-device", gpuDevice(),
        "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
        "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
        "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
    });
    const c2 = try startQemu(args2.items);
    defer c2.kill(io);

    if (!try waitLogN(log2, "gui: ready", 1, "the Nodes app never came up on node 2", spec, polls)) return false;
    // Both machines in the table: itself, and the seed once it has
    // greeted and gossiped (which takes a moment after boot).
    if (!try waitLogN(log2, "nodes: members=2 up=2", 1, "the table never listed both nodes", spec, polls)) return false;

    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log2);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    const g = waitListGeom(spec, log2, polls, "nodes") orelse {
        reportFailure(spec.name, "the table's geometry was never logged", log2);
        return false;
    };
    if (listCount(readLog(log2), "nodes") != 2) return sfail(spec, log2, "the table did not show two nodes");
    _ = q.screendump(check_dir ++ "/nodes.ppm");
    // Select the peer — the row the app said is node 1 — and check it.
    const row = nodeRow(readLog(log2), "1") orelse {
        reportFailure(spec.name, "the table never said which row is node 1", log2);
        return false;
    };
    if (!clickScanout(&q, g[0], g[1] + g[2] * row + g[2] / 2)) return sfail(spec, log2, "select node 1");
    if (!try waitLogN(log2, "gui: widget check at", 1, "the Check button never appeared", spec, polls)) return false;
    sleepMs(300);
    const check = widgetCenter(readLog(log2), "check") orelse {
        reportFailure(spec.name, "no Check button was logged", log2);
        return false;
    };
    if (!clickScanout(&q, check[0], check[1])) return sfail(spec, log2, "click Check");
    // The peer really ran a stage: the fabric spawned mshrun on node 1,
    // ran `now` there, and the value came back.
    if (!try waitLogN(log2, "fab: remote node=1 ok=true", 1, "node 1 did not answer the check", spec, polls)) return false;
    sleepMs(600);
    _ = q.screendump(check_dir ++ "/nodes-checked.ppm");
    // Close: the app is essential, so the boot ends.
    if (!q.chord("meta_l", "w")) return sfail(spec, log2, "close Nodes");
    return try waitLogN(log2, "nodes: closed", 1, "Nodes did not close", spec, polls);
}

fn runNetBrowse(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.img", .{ check_dir, spec.name });
    const disk2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.img", .{ check_dir, spec.name });
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.log", .{ check_dir, spec.name });
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.log", .{ check_dir, spec.name });
    for ([_][]const u8{ disk1, disk2, log1, log2 }) |f| cwd.deleteFile(io, f) catch {};
    try makeDisk(disk1);
    try makeDisk(disk2);

    // Node 1: the fabric seed on the hub, serving its files as "browse".
    var args1: std.ArrayList([]const u8) = .empty;
    try appendBase(&args1, log1, bin, "netbrowse-node1", "profile=browsehost node=1");
    try appendDisk(&args1, disk1);
    try args1.appendSlice(gpa, &.{
        "-netdev", "hubport,id=h1,hubid=0",
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s2,listen=127.0.0.1:{d}", .{floginPort()}),
        "-netdev", "hubport,id=h2,hubid=0,netdev=s2",
    });
    const c1 = try startQemu(args1.items);
    defer c1.kill(io);
    sleepMs(1000);

    // Node 2: the explorer — a fabric client with the graphical devices
    // (gpu + keyboard + tablet, so rows can be clicked) and QMP to drive it.
    var args2: std.ArrayList([]const u8) = .empty;
    try appendBase(&args2, log2, bin, "netbrowse-node2", "profile=netbrowse node=2");
    try appendDisk(&args2, disk2);
    try args2.appendSlice(gpa, &.{
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=n0,connect=127.0.0.1:{d}", .{floginPort()}),
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
        "-device", gpuDevice(),
        "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
        "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
        "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
    });
    const c2 = try startQemu(args2.items);
    defer c2.kill(io);

    if (!try waitLogN(log2, "gui: ready", 1, "the explorer never came up on node 2", spec, polls)) return false;

    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log2);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    // The Network sidebar lists node 1 (the one live peer); click its row to
    // browse it. The list only appears once node 1 has joined and gossiped
    // its membership, so poll the geometry until it is logged.
    var geom: ?[4]u32 = parseListGeom(readLog(log2), "network");
    var tries: usize = 0;
    while (geom == null and tries < 40) : (tries += 1) {
        sleepMs(250);
        geom = parseListGeom(readLog(log2), "network");
    }
    const g = geom orelse {
        reportFailure(spec.name, "the Network sidebar never listed a peer", log2);
        return false;
    };
    if (!clickScanout(&q, g[0], g[1] + g[2] / 2)) {
        reportFailure(spec.name, "QMP could not click the peer", log2);
        return false;
    }
    sleepMs(600); // let the click switch to remote mode and re-list node 1
    // Close the window; the explorer echoes the node it browsed and the row
    // count on its way out.
    const c = parseDot(readLog(log2), "close=") orelse {
        reportFailure(spec.name, "could not find the close dot", log2);
        return false;
    };
    if (!clickScanout(&q, c[0], c[1])) {
        reportFailure(spec.name, "QMP could not click close", log2);
        return false;
    }
    // node=1 proves the peer was selected; a non-empty listing proves node
    // 2 read node 1's files over the fabric. The close echo reads
    // "explorer: closed at /<path> depth=N ro=.. node=1 rows=N".
    if (!try waitLogN(log2, "node=1 rows=", 1, "the explorer never browsed node 1", spec, polls)) return false;
    const rows = parseAfter(readLog(log2), "rows=") orelse {
        reportFailure(spec.name, "could not parse the remote row count", log2);
        return false;
    };
    if (rows == 0) {
        reportFailure(spec.name, "node 1's listing came back empty over the fabric", log2);
        return false;
    }
    return true;
}

/// The two-node browser drill (stage 12 of the browser arc). Node 1
/// (profile `webfab`) is the fabric seed on the hub and the desktop: the
/// login, the Web app, the cluster network stack. Node 2 (profile
/// `webnode`) joins the fabric, hosts pages for windows elsewhere, and
/// serves the web fixtures on its own stack. The runner signs in on
/// node 1, opens Web, picks node 2 in the Site panel's "Render on" list
/// (the tab's page domain is then spawned on node 2 and polled over the
/// fabric), loads the fixture — which node 1's broker fetches from node
/// 2 across the hub and feeds back to the page there — and checks the
/// heading's colour in node 1's page rect: pixels painted on node 2.
/// Then it closes the window (node 2 reports the page closed) and logs
/// out; the PASS is node 1's clean exit.
fn runWebFab(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.img", .{ check_dir, spec.name });
    const disk2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.img", .{ check_dir, spec.name });
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.log", .{ check_dir, spec.name });
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.log", .{ check_dir, spec.name });
    for ([_][]const u8{ disk1, disk2, log1, log2 }) |f| cwd.deleteFile(io, f) catch {};
    try makeDisk(disk1);
    try makeDisk(disk2);

    // Node 1: the desktop on the hub (the fabric seed), with the
    // graphical devices and QMP to drive it.
    var args1: std.ArrayList([]const u8) = .empty;
    try appendBase(&args1, log1, bin, "webfab-node1", "profile=webfab node=1");
    try appendDisk(&args1, disk1);
    try args1.appendSlice(gpa, &.{
        "-netdev", "hubport,id=h1,hubid=0",
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
        "-object", try std.fmt.allocPrint(gpa, "filter-dump,id=webfab1,netdev=h1,file={s}/webfab-node1.pcap", .{check_dir}),
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s2,listen=127.0.0.1:{d}", .{floginPort()}),
        "-netdev", "hubport,id=h2,hubid=0,netdev=s2",
        "-device", gpuDevice(),
        "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
        "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
        "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
    });
    const c1 = try startQemu(args1.items);
    defer c1.kill(io);
    sleepMs(1000);

    // Node 2: the page host, joining through the socket to node 1's hub.
    var args2: std.ArrayList([]const u8) = .empty;
    try appendBase(&args2, log2, bin, "webfab-node2", "profile=webnode node=2");
    try appendDisk(&args2, disk2);
    try args2.appendSlice(gpa, &.{
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=n0,connect=127.0.0.1:{d}", .{floginPort()}),
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
        "-object", try std.fmt.allocPrint(gpa, "filter-dump,id=webfab2,netdev=n0,file={s}/webfab-node2.pcap", .{check_dir}),
    });
    const c2 = try startQemu(args2.items);
    defer c2.kill(io);

    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log1);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!try desktopSignIn(spec, log1, polls, &q, "alice", "alice-pass")) return false;
    if (!try waitLogN(log1, "topbar: ready", 1, "the desktop top bar never came up", spec, polls)) return false;
    if (!try waitLogN(log1, "dock: ready", 1, "the desktop dock never came up", spec, polls)) return false;
    if (!try waitLogN(log2, "webnode: serving pages", 1, "node 2's page host never came up", spec, polls)) return false;
    if (!try waitLogN(log2, "webfix: serving http", 1, "node 2's fixture server never came up", spec, polls)) return false;
    // Web is pill 5 (order 55, after Settings, Demo, Files, Terminal, Editor).
    const pill = try waitDockItem(spec, log1, polls, 5, 1, "could not parse the dock's Web pill") orelse return false;
    if (!clickScanout(&q, pill[0], pill[1])) return sfail(spec, log1, "click the Web pill");
    if (!try waitLogN(log1, "dock: activate browser", 1, "the Web pill did not launch the browser", spec, polls)) return false;
    if (!try waitLogN(log1, "gui: widget url-t1 at", 1, "the first tab's address field never appeared", spec, polls)) return false;
    sleepMs(500);
    // The Site panel's "Render on" list: this machine, then the live
    // peers. Node 2 appears once membership has gossiped; the panel is
    // toggled until it lists two rows.
    if (!openSiteList(spec, log1, &q, "render", "the Render-on list never listed node 2")) return false;
    const g = parseListGeom(readLog(log1), "render") orelse {
        reportFailure(spec.name, "could not parse the Render-on list's geometry", log1);
        return false;
    };
    // The second row is node 2.
    if (!clickScanout(&q, g[0], g[1] + g[2] + g[2] / 2)) return sfail(spec, log1, "click node 2 in the Render-on list");
    if (!try waitLogN(log1, "page t1: hosted on node 2", 1, "the page was not hosted on node 2", spec, polls)) return false;
    if (!try waitLogN(log2, "webnode: page 0 spawned", 1, "node 2 never spawned the page", spec, polls)) return false;
    // The fixture node 2 serves, typed into the tab: the page on node 2
    // asks node 1's broker, which fetches across the hub and feeds it back.
    const field1 = widgetCenter(readLog(log1), "url-t1") orelse return sfail(spec, log1, "find the address field");
    if (!clickScanout(&q, field1[0], field1[1])) return sfail(spec, log1, "click the address field");
    sleepMs(200);
    if (!q.typeText("http://node2.moss.test:8080/")) return sfail(spec, log1, "type the fixture URL");
    if (!q.sendKey("ret")) return sfail(spec, log1, "press Enter in the address field");
    if (!try waitLogN(log1, "page t1: load done", 1, "the remote page never loaded the fixture", spec, polls)) return false;
    if (!try waitLogN(log1, "page t1: title \"moss fixture: home\"", 1, "the remote page never reported the fixture's title", spec, polls)) return false;
    // The rows cross the fabric in pieces behind the load; give them a moment.
    sleepMs(2500);
    _ = q.screendump(check_dir ++ "/webfab-front.ppm");
    const front = readPpm(check_dir ++ "/webfab-front.ppm") orelse return sfail(spec, log1, "read the screendump");
    const r1 = pageRect(readLog(log1), "t1") orelse {
        reportFailure(spec.name, "could not parse the page's rect", log1);
        return false;
    };
    const heading = countRgbIn(front, r1, 51, 102, 153);
    if (heading < 20) {
        var b: [96]u8 = undefined;
        reportFailure(spec.name, std.fmt.bufPrint(&b, "the heading's colour is not in the page rect ({d} pixels)", .{heading}) catch "no heading", log1);
        return false;
    }
    // Close the window: the remote page is reaped, and node 2 says so.
    const c = parseDot(readLog(log1), "close=") orelse {
        reportFailure(spec.name, "could not find the close dot", log1);
        return false;
    };
    if (!clickScanout(&q, c[0], c[1])) return sfail(spec, log1, "click close");
    if (!try waitLogN(log1, "browser: closed tabs=1", 1, "the browser never closed", spec, polls)) return false;
    if (!try waitLogN(log1, "page t1: reaped", 1, "the window's exit did not reap its page", spec, polls)) return false;
    if (!try waitLogN(log2, "webnode: page 0 closed by its window", 1, "node 2 never heard the page close", spec, polls)) return false;
    sleepMs(300);
    if (!try desktopLogout(spec, log1, polls, &q)) return false;
    const v = watch(log1, spec, spec.extra, polls);
    if (!v.ok) {
        reportFailure(spec.name, v.why, log1);
        return false;
    }
    return true;
}

/// The exit-node drill (the other half of stage 12). Node 1 is the
/// `webfab` desktop again; node 2 (profile `webexithost`) runs the exit
/// and serves the fixtures on its own stack, where its name server
/// says `www.moss.test` is loopback. Node 1 can resolve that name too —
/// to its own loopback, where nothing listens — so the tab's first load
/// fails; the runner then picks node 2 in the Site panel's "Fetch via"
/// list, the page reloads through node 2's exit, and the heading's
/// colour lands in node 1's page rect: a page fetched through a peer.
fn runWebExit(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.img", .{ check_dir, spec.name });
    const disk2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.img", .{ check_dir, spec.name });
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.log", .{ check_dir, spec.name });
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.log", .{ check_dir, spec.name });
    for ([_][]const u8{ disk1, disk2, log1, log2 }) |f| cwd.deleteFile(io, f) catch {};
    try makeDisk(disk1);
    try makeDisk(disk2);

    var args1: std.ArrayList([]const u8) = .empty;
    try appendBase(&args1, log1, bin, "webexit-node1", "profile=webfab node=1");
    try appendDisk(&args1, disk1);
    try args1.appendSlice(gpa, &.{
        "-netdev", "hubport,id=h1,hubid=0",
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s2,listen=127.0.0.1:{d}", .{floginPort()}),
        "-netdev", "hubport,id=h2,hubid=0,netdev=s2",
        "-device", gpuDevice(),
        "-device", "virtio-keyboard-pci,disable-legacy=on,iommu_platform=on",
        "-device", "virtio-tablet-pci,disable-legacy=on,iommu_platform=on",
        "-qmp",    try std.fmt.allocPrint(gpa, "tcp:127.0.0.1:{d},server=on,wait=off", .{qmpPort()}),
    });
    const c1 = try startQemu(args1.items);
    defer c1.kill(io);
    sleepMs(1000);

    var args2: std.ArrayList([]const u8) = .empty;
    try appendBase(&args2, log2, bin, "webexit-node2", "profile=webexithost node=2");
    try appendDisk(&args2, disk2);
    try args2.appendSlice(gpa, &.{
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=n0,connect=127.0.0.1:{d}", .{floginPort()}),
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
    });
    const c2 = try startQemu(args2.items);
    defer c2.kill(io);

    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log1);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!try desktopSignIn(spec, log1, polls, &q, "alice", "alice-pass")) return false;
    if (!try waitLogN(log1, "topbar: ready", 1, "the desktop top bar never came up", spec, polls)) return false;
    if (!try waitLogN(log1, "dock: ready", 1, "the desktop dock never came up", spec, polls)) return false;
    if (!try waitLogN(log2, "webexit: serving fetches", 1, "node 2's exit never came up", spec, polls)) return false;
    if (!try waitLogN(log2, "webfix: serving http", 1, "node 2's fixture server never came up", spec, polls)) return false;
    const pill = try waitDockItem(spec, log1, polls, 5, 1, "could not parse the dock's Web pill") orelse return false;
    if (!clickScanout(&q, pill[0], pill[1])) return sfail(spec, log1, "click the Web pill");
    if (!try waitLogN(log1, "dock: activate browser", 1, "the Web pill did not launch the browser", spec, polls)) return false;
    if (!try waitLogN(log1, "gui: widget url-t1 at", 1, "the first tab's address field never appeared", spec, polls)) return false;
    sleepMs(500);
    // Direct first: the name resolves here to loopback, where nothing
    // listens, so the load fails.
    const field1 = widgetCenter(readLog(log1), "url-t1") orelse return sfail(spec, log1, "find the address field");
    if (!clickScanout(&q, field1[0], field1[1])) return sfail(spec, log1, "click the address field");
    sleepMs(200);
    if (!q.typeText("http://www.moss.test:8080/")) return sfail(spec, log1, "type the fixture URL");
    if (!q.sendKey("ret")) return sfail(spec, log1, "press Enter in the address field");
    if (!try waitLogN(log1, "page t1: load failed", 1, "the direct load did not fail as it should", spec, polls)) return false;
    // Through node 2: the Site panel's "Fetch via" list, second row.
    if (!openSiteList(spec, log1, &q, "exit", "the Fetch-via list never listed node 2")) return false;
    const g = parseListGeom(readLog(log1), "exit") orelse {
        reportFailure(spec.name, "could not parse the Fetch-via list's geometry", log1);
        return false;
    };
    if (!clickScanout(&q, g[0], g[1] + g[2] + g[2] / 2)) return sfail(spec, log1, "click node 2 in the Fetch-via list");
    if (!try waitLogN(log1, "page t1: fetching through node 2", 1, "the tab's fetches did not move to node 2", spec, polls)) return false;
    if (!try waitLogN(log2, "webexit: client 0: a window's fetches come through here", 1, "node 2's exit never took the client", spec, polls)) return false;
    if (!try waitLogN(log1, "page t1: load done", 1, "the page never loaded through the exit", spec, polls)) return false;
    if (!try waitLogN(log1, "page t1: title \"moss fixture: home\"", 1, "the page never reported the fixture's title", spec, polls)) return false;
    if (!try waitLogN(log2, "webexit: client 0: opened http://www.moss.test:8080/", 1, "node 2's exit never opened the fixture", spec, polls)) return false;
    sleepMs(1000);
    _ = q.screendump(check_dir ++ "/webexit-front.ppm");
    const front = readPpm(check_dir ++ "/webexit-front.ppm") orelse return sfail(spec, log1, "read the screendump");
    const r1 = pageRect(readLog(log1), "t1") orelse {
        reportFailure(spec.name, "could not parse the page's rect", log1);
        return false;
    };
    const heading = countRgbIn(front, r1, 51, 102, 153);
    if (heading < 20) {
        var b: [96]u8 = undefined;
        reportFailure(spec.name, std.fmt.bufPrint(&b, "the heading's colour is not in the page rect ({d} pixels)", .{heading}) catch "no heading", log1);
        return false;
    }
    const c = parseDot(readLog(log1), "close=") orelse {
        reportFailure(spec.name, "could not find the close dot", log1);
        return false;
    };
    if (!clickScanout(&q, c[0], c[1])) return sfail(spec, log1, "click close");
    if (!try waitLogN(log1, "browser: closed tabs=1", 1, "the browser never closed", spec, polls)) return false;
    if (!try waitLogN(log2, "webexit: client 0: gone", 1, "node 2's exit never heard the window close", spec, polls)) return false;
    sleepMs(300);
    if (!try desktopLogout(spec, log1, polls, &q)) return false;
    const v = watch(log1, spec, spec.extra, polls);
    if (!v.ok) {
        reportFailure(spec.name, v.why, log1);
        return false;
    }
    return true;
}

/// The cross-node signal drill. Node 1 (profile `fabsig`) is the fabric
/// seed: it creates a notification signal, publishes it on the fabric as
/// "evt", and blocks in `wait`. Node 2 (profile `fabsigtx`) joins over the
/// socket and rings the bell — `notify 1 "evt" 5`, forty times over ~20s —
/// so the very first frame that lands wakes node 1 with bits=5. No display,
/// no QMP: the whole exchange is a one-way `fw_notify` frame across the
/// wire. We watch node 1's log for the wake, then for its clean shutdown.
fn runFabSignal(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.img", .{ check_dir, spec.name });
    const disk2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.img", .{ check_dir, spec.name });
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.log", .{ check_dir, spec.name });
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.log", .{ check_dir, spec.name });
    for ([_][]const u8{ disk1, disk2, log1, log2 }) |f| cwd.deleteFile(io, f) catch {};
    try makeDisk(disk1);
    try makeDisk(disk2);

    // Node 1: the fabric seed on the hub, listening for node 2, running the
    // waiter that publishes "evt" and blocks in `wait`.
    var args1: std.ArrayList([]const u8) = .empty;
    try appendBase(&args1, log1, bin, "fabsig-node1", "profile=fabsig node=1");
    try appendDisk(&args1, disk1);
    try args1.appendSlice(gpa, &.{
        "-netdev", "hubport,id=h1,hubid=0",
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s2,listen=127.0.0.1:{d}", .{floginPort()}),
        "-netdev", "hubport,id=h2,hubid=0,netdev=s2",
    });
    const c1 = try startQemu(args1.items);
    defer c1.kill(io);
    sleepMs(1000);

    // Node 2: the signaler — joins the fabric and rings the bell.
    var args2: std.ArrayList([]const u8) = .empty;
    try appendBase(&args2, log2, bin, "fabsig-node2", "profile=fabsigtx node=2");
    try appendDisk(&args2, disk2);
    try args2.appendSlice(gpa, &.{
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=n0,connect=127.0.0.1:{d}", .{floginPort()}),
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
    });
    const c2 = try startQemu(args2.items);
    defer c2.kill(io);

    // Node 1 wakes (bits=5) only after node 2's notify frame crosses the
    // wire, so this line proves the whole path; then it shuts down clean.
    const verdict = watch(log1, spec, spec.extra, polls);
    if (!verdict.ok) {
        reportFailure(spec.name, verdict.why, log1);
        return false;
    }
    return true;
}

/// The remote-browse drill: node 1 (the fabric seed) dials node 2's
/// `browse` service over the fabric and lists node 2's disk root; node 2
/// runs the durable browse service over a read-only view of its own disk.
/// A non-empty listing crossing the wire proves remote file browsing.
fn runBrowse(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.img", .{ check_dir, spec.name });
    const disk2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.img", .{ check_dir, spec.name });
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.log", .{ check_dir, spec.name });
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.log", .{ check_dir, spec.name });
    for ([_][]const u8{ disk1, disk2, log1, log2 }) |f| cwd.deleteFile(io, f) catch {};
    try makeDisk(disk1);
    try makeDisk(disk2);

    // Node 1: the fabric seed on the hub, running the browse client.
    var args1: std.ArrayList([]const u8) = .empty;
    try appendBase(&args1, log1, bin, "browse-node1", "profile=browse node=1");
    try appendDisk(&args1, disk1);
    try args1.appendSlice(gpa, &.{
        "-netdev", "hubport,id=h1,hubid=0",
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s2,listen=127.0.0.1:{d}", .{floginPort()}),
        "-netdev", "hubport,id=h2,hubid=0,netdev=s2",
    });
    const c1 = try startQemu(args1.items);
    defer c1.kill(io);
    sleepMs(1000);

    // Node 2: joins the fabric and serves the browse service over its disk.
    var args2: std.ArrayList([]const u8) = .empty;
    try appendBase(&args2, log2, bin, "browse-node2", "profile=browsehost node=2");
    try appendDisk(&args2, disk2);
    try args2.appendSlice(gpa, &.{
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=n0,connect=127.0.0.1:{d}", .{floginPort()}),
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
    });
    const c2 = try startQemu(args2.items);
    defer c2.kill(io);

    // Node 1 prints the count only after its call reaches node 2, node 2
    // lists its local view, and the rows cross back — the whole path.
    const verdict = watch(log1, spec, spec.extra, polls);
    if (!verdict.ok) {
        reportFailure(spec.name, verdict.why, log1);
        return false;
    }
    // The listing must be non-empty (node 2's disk root has the hierarchy).
    if (std.mem.indexOf(u8, readLog(log1), "browse: node 2 root has 0 entries") != null) {
        reportFailure(spec.name, "the remote listing came back empty", log1);
        return false;
    }
    return true;
}

fn runFlogin(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1.img", .{ check_dir, spec.name });
    const disk2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2.img", .{ check_dir, spec.name });
    for ([_][]const u8{ disk1, disk2 }) |f| cwd.deleteFile(io, f) catch {};
    try makeDisk(disk1);
    try makeDisk(disk2);
    if (!try floginBoot(spec, bin, disk1, disk2, 1, &flogin_script, "the home is on node 1: a fresh disk here", polls)) return false;
    // Node 2 forgets everything; node 1 keeps alice's home.
    cwd.deleteFile(io, disk2) catch {};
    try makeDisk(disk2);
    return floginBoot(spec, bin, disk1, disk2, 2, &flogin_script2, "the home is on node 1: a fresh disk here", polls);
}

fn floginBoot(spec: Spec, bin: []const u8, disk1: []const u8, disk2: []const u8, boot: u32, script: []const FloginStep, mounted: []const u8, polls: *u64) !bool {
    _ = mounted;
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-node1-{d}.log", .{ check_dir, spec.name, boot });
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-node2-{d}.log", .{ check_dir, spec.name, boot });
    for ([_][]const u8{ log1, log2 }) |f| cwd.deleteFile(io, f) catch {};

    var args1: std.ArrayList([]const u8) = .empty;
    try appendBase(&args1, log1, bin, try std.fmt.allocPrint(gpa, "{s}-node1", .{spec.name}), "profile=flogin node=1");
    try appendDisk(&args1, disk1);
    try args1.appendSlice(gpa, &.{
        "-netdev", "hubport,id=h1,hubid=0",
        "-device", "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=h1",
        "-object", try std.fmt.allocPrint(gpa, "filter-dump,id=f1,netdev=h1,file={s}/{s}-node1-{d}.pcap", .{ check_dir, spec.name, boot }),
        "-netdev", try std.fmt.allocPrint(gpa, "socket,id=s2,listen=127.0.0.1:{d}", .{floginPort()}),
        "-netdev", "hubport,id=h2,hubid=0,netdev=s2",
    });
    const c1 = try startQemu(args1.items);
    defer c1.kill(io);
    sleepMs(1000);

    const port: u16 = shellPort() + 3;
    var args2: std.ArrayList([]const u8) = .empty;
    try appendBase(&args2, log2, bin, try std.fmt.allocPrint(gpa, "{s}-node2", .{spec.name}), "profile=fjoin node=2");
    try appendDisk(&args2, disk2);
    try args2.appendSlice(gpa, &.{
        "-netdev",  try std.fmt.allocPrint(gpa, "socket,id=n0,connect=127.0.0.1:{d}", .{floginPort()}),
        "-device",  "virtio-net-pci,disable-legacy=on,iommu_platform=on,netdev=n0",
        "-object",  try std.fmt.allocPrint(gpa, "filter-dump,id=f2,netdev=n0,file={s}/{s}-node2-{d}.pcap", .{ check_dir, spec.name, boot }),
        "-device",  "virtio-serial-pci,disable-legacy=on,iommu_platform=on",
        // wait=on: node 2 does not start until the drill is listening
        // (see listenConsole).
        "-chardev", try std.fmt.allocPrint(gpa, "socket,id=c0,host=127.0.0.1,port={d},server=on,wait=on", .{port}),
        "-device",  "virtconsole,chardev=c0",
    });
    const c2 = try startQemu(args2.items);
    defer c2.kill(io);
    const tap = (try listenConsole(spec, port, log2, polls)) orelse return false;

    // Node 1 must be serving before anyone logs in on node 2.
    var published = false;
    for (0..600) |_| {
        sleepMs(poll_ms);
        polls.* += 1;
        const content = readLog(log1);
        if (std.mem.indexOf(u8, content, "KERNEL PANIC") != null) break;
        if (std.mem.indexOf(u8, content, "usersvc: published to the pool") != null) {
            published = true;
            break;
        }
    }
    if (!published) {
        reportFailure(spec.name, "node 1 never published its session manager", log1);
        return false;
    }

    if (!waitFor(tap, login_prompt, 600, polls)) {
        reportFailure(spec.name, "no login prompt on node 2", log2);
        return false;
    }
    for (script) |step| {
        tap.clear();
        sockSend(tap.stream, step.send);
        sockSend(tap.stream, "\r");
        const got = (step.expect.len == 0 or waitFor(tap, step.expect, 900, polls)) and
            (step.prompt.len == 0 or waitFor(tap, step.prompt, 900, polls));
        if (!got) {
            std.debug.print("[FAIL] {s}: node 2 console step '{s}' (boot {d}) missing '{s}'\n", .{ spec.name, step.send, boot, step.expect });
            reportFailure(spec.name, "fabric login script step failed", log2);
            return false;
        }
        // Measurements are reported, so every gate run shows the number.
        if (std.mem.startsWith(u8, step.expect, "remote home:")) {
            const line = tap.line(step.expect) orelse "";
            if (std.mem.indexOfScalar(u8, line, '$') != null or std.mem.indexOf(u8, line, " ms") == null) {
                const end = tap.len.load(.acquire);
                std.debug.print("[FAIL] {s}: the measurement was not produced: {s}\n[console] {s}\n", .{ spec.name, line, tap.buf[tap.start..end] });
                reportFailure(spec.name, "a remote-home measurement failed", log2);
                return false;
            }
            std.debug.print("       {s}\n", .{line});
        }
    }
    // The mount is the proof of the transport; the lease's release the
    // proof of the lifecycle — both in the logs.
    const verdict = watch(log2, spec, spec.extra, polls);
    if (!verdict.ok) {
        reportFailure(spec.name, verdict.why, log2);
        return false;
    }
    const n1 = readLog(log1);
    const n2 = readLog(log2);
    if (std.mem.indexOf(u8, n2, "mounted from node 1 (the key stays here)") == null) {
        reportFailure(spec.name, "node 2 never mounted alice's home from node 1", log2);
        return false;
    }
    // The fabric's time: node 2 synced its clock from node 1 — reached by
    // name (node1.moss.test), resolved through the node's own dnsd.
    if (std.mem.indexOf(u8, n2, "clock: synced from node1.moss.test") == null) {
        reportFailure(spec.name, "node 2 never synced its clock from node 1 (by name)", log2);
        return false;
    }
    // The dynamic node map: node2.moss.test is not in the static zone, so
    // it resolves only because the cluster dnsd learned node 2's address
    // from fabsvc's live membership — names track the mesh, not a list.
    if (std.mem.indexOf(u8, n2, "fabname: node2 -> ") == null or
        std.mem.indexOf(u8, n2, "10.77.0.2") == null)
    {
        reportFailure(spec.name, "node 2 never resolved its own name from live membership (dynamic node map)", log2);
        return false;
    }
    if (std.mem.indexOf(u8, n1, "home leased to a session on another node: alice") == null or
        std.mem.indexOf(u8, n1, "lease released on the home of alice") == null)
    {
        reportFailure(spec.name, "node 1 never leased alice's home, or never saw the lease released", log1);
        return false;
    }
    return true;
}

fn sockSend(stream: Io.net.Stream, bytes: []const u8) void {
    var wbuf: [4096]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    writer.interface.writeAll(bytes) catch return;
    writer.interface.flush() catch return;
}

fn tcpConnect(port: u16) !Io.net.Stream {
    const addr = try Io.net.IpAddress.parse("127.0.0.1", port);
    return addr.connect(io, .{ .mode = .stream });
}

// -------------------------------------------------------------- QMP
//
// A minimal QMP client over TCP: enough to hand-shake and drive one
// synchronous command at a time (screendump for real pixels, send-key /
// input-send-event for real input) so the graphical drills can be
// checked the way the net drill is checked from the host. QEMU speaks
// line-delimited JSON; we scan the accumulated bytes for a top-level
// `"return"` (ok) or `"error"` (failed), skipping the greeting and any
// asynchronous events, which carry neither. The display drills open the
// port with `-qmp tcp:127.0.0.1:<qmpPort()>,server=on,wait=off`.

fn qmpPort() u16 {
    return hostPort(13);
}

const Qmp = struct {
    stream: Io.net.Stream,
    buf: [16384]u8 = undefined,
    len: usize = 0,

    fn close(q: *Qmp) void {
        q.stream.close(io);
    }

    fn send(q: *Qmp, line: []const u8) void {
        sockSend(q.stream, line);
        sockSend(q.stream, "\n");
    }

    /// Wait (bounded, ~10s) for a reply object; true on `"return"`,
    /// false on `"error"`, timeout, or a closed connection.
    fn awaitReply(q: *Qmp) bool {
        q.len = 0;
        var tries: usize = 0;
        while (tries < 100) : (tries += 1) {
            if (std.mem.indexOf(u8, q.buf[0..q.len], "\"return\"") != null) return true;
            if (std.mem.indexOf(u8, q.buf[0..q.len], "\"error\"") != null) return false;
            var pfd = [_]std.posix.pollfd{.{ .fd = q.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&pfd, 100) catch return false;
            if (ready == 0) continue;
            if (q.len == q.buf.len) return false; // reply larger than we hold
            const n = std.posix.read(q.stream.socket.handle, q.buf[q.len..]) catch return false;
            if (n == 0) return false;
            q.len += n;
        }
        return false;
    }

    fn execute(q: *Qmp, line: []const u8) bool {
        q.send(line);
        return q.awaitReply();
    }

    /// Write the current scanout to `ppm_path` (QEMU's binary P6).
    fn screendump(q: *Qmp, ppm_path: []const u8) bool {
        // x86 also has the firmware's VGA console. QMP's default display
        // is that console, not the virtio scanout the graphical drill uses.
        const cmd = std.fmt.allocPrint(gpa, "{{\"execute\":\"screendump\",\"arguments\":{{\"filename\":\"{s}\",\"device\":\"moss-gpu\"}}}}", .{shotPath(ppm_path)}) catch return false;
        return q.execute(cmd);
    }

    /// Run a monitor (HMP) command and return its whole reply — the
    /// JSON object, read to its closing newline, since a register dump
    /// is many kilobytes and `awaitReply` stops at the first `return`.
    fn hmp(q: *Qmp, cmdline: []const u8) ?[]const u8 {
        const cmd = std.fmt.allocPrint(gpa, "{{\"execute\":\"human-monitor-command\",\"arguments\":{{\"command-line\":\"{s}\"}}}}", .{cmdline}) catch return null;
        q.send(cmd);
        var out: std.ArrayList(u8) = .empty;
        var tries: usize = 0;
        while (tries < 100) : (tries += 1) {
            if (out.items.len > 0 and std.mem.endsWith(u8, out.items, "}\r\n") and (std.mem.indexOf(u8, out.items, "\"return\"") != null or std.mem.indexOf(u8, out.items, "\"error\"") != null)) break;
            var pfd = [_]std.posix.pollfd{.{ .fd = q.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&pfd, 100) catch return null;
            if (ready == 0) continue;
            var chunk: [4096]u8 = undefined;
            const n = std.posix.read(q.stream.socket.handle, &chunk) catch return null;
            if (n == 0) break;
            out.appendSlice(gpa, chunk[0..n]) catch return null;
        }
        return out.items;
    }

    /// Press and release one key (a QEMU qcode, e.g. "h"). QEMU translates
    /// it to the guest's evdev keycode for the virtio keyboard.
    fn sendKey(q: *Qmp, qcode: []const u8) bool {
        const down = std.fmt.allocPrint(gpa, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"events\":[{{\"type\":\"key\",\"data\":{{\"down\":true,\"key\":{{\"type\":\"qcode\",\"data\":\"{s}\"}}}}}}]}}}}", .{qcode}) catch return false;
        if (!q.execute(down)) return false;
        const up = std.fmt.allocPrint(gpa, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"events\":[{{\"type\":\"key\",\"data\":{{\"down\":false,\"key\":{{\"type\":\"qcode\",\"data\":\"{s}\"}}}}}}]}}}}", .{qcode}) catch return false;
        return q.execute(up);
    }

    fn chord(q: *Qmp, modifier: []const u8, key: []const u8) bool {
        const down = std.fmt.allocPrint(gpa, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"events\":[{{\"type\":\"key\",\"data\":{{\"down\":true,\"key\":{{\"type\":\"qcode\",\"data\":\"{s}\"}}}}}}]}}}}", .{modifier}) catch return false;
        if (!q.execute(down)) return false;
        const ok = q.sendKey(key);
        const up = std.fmt.allocPrint(gpa, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"events\":[{{\"type\":\"key\",\"data\":{{\"down\":false,\"key\":{{\"type\":\"qcode\",\"data\":\"{s}\"}}}}}}]}}}}", .{modifier}) catch return false;
        return q.execute(up) and ok;
    }

    fn chord2(q: *Qmp, first: []const u8, second: []const u8, key: []const u8) bool {
        const down = std.fmt.allocPrint(gpa, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"events\":[{{\"type\":\"key\",\"data\":{{\"down\":true,\"key\":{{\"type\":\"qcode\",\"data\":\"{s}\"}}}}}}]}}}}", .{first}) catch return false;
        if (!q.execute(down)) return false;
        const ok = q.chord(second, key);
        const up = std.fmt.allocPrint(gpa, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"events\":[{{\"type\":\"key\",\"data\":{{\"down\":false,\"key\":{{\"type\":\"qcode\",\"data\":\"{s}\"}}}}}}]}}}}", .{first}) catch return false;
        return q.execute(up) and ok;
    }

    /// Move the absolute pointer (a virtio tablet) to (x, y), each an
    /// axis value in 0..32767. QEMU wants both axes in one event group.
    fn sendPointer(q: *Qmp, x: u32, y: u32) bool {
        const cmd = std.fmt.allocPrint(gpa, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"events\":[{{\"type\":\"abs\",\"data\":{{\"axis\":\"x\",\"value\":{d}}}}},{{\"type\":\"abs\",\"data\":{{\"axis\":\"y\",\"value\":{d}}}}}]}}}}", .{ x, y }) catch return false;
        return q.execute(cmd);
    }

    /// Press or release the left pointer button.
    fn sendClick(q: *Qmp, down: bool) bool {
        return q.sendButton("left", down);
    }

    /// Press or release a named pointer button ("left", "middle", "right").
    fn sendButton(q: *Qmp, button: []const u8, down: bool) bool {
        const cmd = std.fmt.allocPrint(gpa, "{{\"execute\":\"input-send-event\",\"arguments\":{{\"events\":[{{\"type\":\"btn\",\"data\":{{\"button\":\"{s}\",\"down\":{s}}}}}]}}}}", .{ button, if (down) "true" else "false" }) catch return false;
        return q.execute(cmd);
    }

    /// Type a line of lowercase letters, digits, spaces and newlines by
    /// their qcodes (enough for a simple shell command).
    fn typeText(q: *Qmp, s: []const u8) bool {
        for (s) |c| {
            if (c >= 'A' and c <= 'Z') {
                if (!q.chord("shift", &.{c - 'A' + 'a'})) return false;
                sleepMs(5);
                continue;
            }
            const shifted: ?[]const u8 = switch (c) {
                '!' => "1",
                '(' => "9",
                ')' => "0",
                '{' => "bracket_left",
                '}' => "bracket_right",
                '"' => "apostrophe",
                '?' => "slash",
                '|' => "backslash",
                ':' => "semicolon",
                '_' => "minus",
                '&' => "7",
                '#' => "3",
                '$' => "4",
                '+' => "equal",
                '*' => "8",
                '^' => "6",
                '%' => "5",
                '@' => "2",
                else => null,
            };
            if (shifted) |key| {
                if (!q.chord("shift", key)) return false;
            } else {
                const qcode: []const u8 = switch (c) {
                    'a'...'z', '0'...'9' => &.{c},
                    ' ' => "spc",
                    '-' => "minus",
                    '\n' => "ret",
                    '/' => "slash",
                    '.' => "dot",
                    '=' => "equal",
                    ';' => "semicolon",
                    ',' => "comma",
                    '[' => "bracket_left",
                    ']' => "bracket_right",
                    '\\' => "backslash",
                    else => {
                        // Said, since the drill that asked fails with no
                        // reason of its own (`*` and `#` were found so).
                        std.debug.print("runner: typeText has no key for '{c}'\n", .{c});
                        return false;
                    },
                };
                if (!q.sendKey(qcode)) return false;
            }
            sleepMs(5);
        }
        return true;
    }
};

/// Connect to the QMP port (retrying while QEMU comes up) and complete
/// the capabilities handshake.
fn qmpConnect(port: u16) !Qmp {
    var conn: ?Io.net.Stream = null;
    for (0..50) |_| {
        conn = tcpConnect(port) catch {
            if (machinesGone()) return error.QmpConnect;
            sleepMs(poll_ms);
            continue;
        };
        break;
    }
    var q = Qmp{ .stream = conn orelse return error.QmpConnect };
    // No send or read on this socket waits for ever. A gate stood five
    // hours (2026-12-13) with a worker asleep in a socket wait on a
    // guest that had panicked and halted; which call it was is not
    // known, the stack being unreadable, so every one is bounded.
    const tv = std.posix.timeval{ .sec = 10, .usec = 0 };
    std.posix.setsockopt(q.stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    std.posix.setsockopt(q.stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
    if (!q.execute("{\"execute\":\"qmp_capabilities\"}")) {
        q.close();
        return error.QmpHandshake;
    }
    return q;
}

const Ppm = struct { w: usize, h: usize, px: []const u8 };

/// Parse a QEMU screendump (binary P6, maxval 255). Null on malformation.
fn readPpm(path: []const u8) ?Ppm {
    const data = cwd.readFileAlloc(io, shotPath(path), gpa, .limited(64 << 20)) catch return null;
    if (data.len < 2 or data[0] != 'P' or data[1] != '6') return null;
    var i: usize = 2;
    const w = ppmUint(data, &i) orelse return null;
    const h = ppmUint(data, &i) orelse return null;
    const maxv = ppmUint(data, &i) orelse return null;
    if (maxv != 255 or i >= data.len) return null;
    i += 1; // the single whitespace byte after maxval, then the pixels
    const need = w * h * 3;
    if (data.len - i < need) return null;
    return .{ .w = w, .h = h, .px = data[i .. i + need] };
}

fn ppmUint(data: []const u8, i: *usize) ?usize {
    while (i.* < data.len and (data[i.*] == ' ' or data[i.*] == '\n' or data[i.*] == '\t' or data[i.*] == '\r')) i.* += 1;
    var v: usize = 0;
    var any = false;
    while (i.* < data.len and data[i.*] >= '0' and data[i.*] <= '9') : (i.* += 1) {
        v = v * 10 + (data[i.*] - '0');
        any = true;
    }
    return if (any) v else null;
}

/// A log as read for matching: every line's clock stamp removed (see
/// stripLine), so markers name what was said, not when.
/// A warm drill's second run reads the log from here on (what the first
/// run's boot wrote is behind it). Per worker thread: drills run several
/// at a time, and while this was one for the whole runner, a warm
/// drill's second run (restart, keptring) made every drill beside it read
/// its own log from that offset, an empty log for most; and keptring's
/// end set it to 0 under restart's second run (2026-12-10: a gate with
/// twenty x86_64 rows failed at once, restart hung among them).
threadlocal var log_skip: usize = 0;

fn readLog(path: []const u8) []const u8 {
    const all = readLogAll(path);
    return all[@min(log_skip, all.len)..];
}

/// A file QEMU is still writing, read whole. Not `readFileAlloc`: std's
/// reader takes the file's size once and subtracts its position from it
/// (Io/Writer.zig `sendFile`), and a log that grew between the two made
/// that an integer overflow and the runner a core dump, with every
/// drill beside it (a gate on a loaded host, 2026-12-15).
fn readGrowing(path: []const u8, max: usize) ?[]u8 {
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0) catch return null;
    defer _ = std.os.linux.close(fd);
    var buf = gpa.alloc(u8, 64 << 10) catch return null;
    var n: usize = 0;
    while (true) {
        if (n == buf.len) {
            if (buf.len >= max) break;
            buf = gpa.realloc(buf, @min(buf.len * 2, max)) catch break;
        }
        const got = std.posix.read(fd, buf[n..]) catch break;
        if (got == 0) break;
        n += got;
    }
    // Shrunk to what was read: the caller frees it by this length.
    return gpa.realloc(buf, n) catch {
        gpa.free(buf);
        return null;
    };
}

fn readLogAll(path: []const u8) []const u8 {
    const raw: []u8 = readGrowing(path, 4 << 20) orelse return "";
    var out = gpa.alloc(u8, raw.len) catch return raw;
    // The raw text is copied, stamps stripped, into `out`: it goes. (The
    // answer is still never freed: callers hold it across reads. Every
    // poll kept two copies of the whole log until 2026-12-10, and a long
    // drill's polls beside the others ran the runner out of memory, and
    // a read came back empty: "could not parse the dock's pill".)
    defer gpa.free(raw);
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) {
            out[n] = '\n';
            n += 1;
        }
        first = false;
        n += stripLine(out[n..], line);
    }
    return out[0..n];
}

/// One log line with its clock stamps (`03:14:22.123 ` or `+12.345 `)
/// removed: at the start, and again after a guest's `guest| ` prefix
/// wherever that sits — a guest's console comes through the host VMM's
/// own stamped log line. Returns the length written to `out`.
fn stripLine(out: []u8, line: []const u8) usize {
    var n: usize = 0;
    var rest = line[stampLen(line)..];
    for ([_][]const u8{ "guest| ", "guest> " }) |pre| {
        if (std.mem.indexOf(u8, rest, pre)) |at| {
            const head = rest[0 .. at + pre.len];
            @memcpy(out[n .. n + head.len], head);
            n += head.len;
            rest = rest[head.len..];
            break;
        }
    }
    rest = rest[stampLen(rest)..];
    @memcpy(out[n .. n + rest.len], rest);
    return n + rest.len;
}

test "a machine that exited is seen gone after one more look, said, and still reaped by kill" {
    io = std.testing.io;
    gpa = std.heap.smp_allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/m.log", .{tmp.sub_path});
    // As QEMU does when its QMP port is taken: a line on stderr, status 1.
    machinesReset("machine-test");
    const c = try startQemu(&.{ "sh", "-c", "echo 'Failed to find an available port: Address already in use' >&2; exit 1", "sh", "-serial", try std.fmt.allocPrint(gpa, "file:{s}", .{log}) });
    defer c.kill(io);
    var looks: usize = 0;
    while (!machinesGone()) : (looks += 1) {
        try std.testing.expect(looks < 100);
        sleepMs(20);
    }
    try std.testing.expect(gone_said);
    try std.testing.expect(c.id != null); // a zombie, for kill to reap
    const end = machineEnded(c).?;
    try std.testing.expectEqual(@as(u8, 1), end.code);
    try std.testing.expect(std.mem.indexOf(u8, readTail(try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/m-qemu.err", .{tmp.sub_path}), 600), "Address already in use") != null);
    // A machine still running is not gone.
    machinesReset("machine-test-2");
    const d = try startQemu(&.{ "sleep", "5" });
    defer d.kill(io);
    try std.testing.expect(!machinesGone());
    try std.testing.expect(!machinesGone());
}

test "stripLine removes the host's and the guest's stamps" {
    var buf: [128]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "+0.035 [info ] smmu: up", "[info ] smmu: up" },
        .{ "19:27:50.469 [vmm] guest| +0.502 [info ] smp: 4 cores online", "[vmm] guest| [info ] smp: 4 cores online" },
        .{ "guest| 03:14:22.123 [init] init: system up", "guest| [init] init: system up" },
        .{ "03:14:22.123Z [init] init: system up", "[init] init: system up" },
        .{ "guest> ok", "guest> ok" },
        .{ "no stamp here", "no stamp here" },
        .{ "", "" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], buf[0..stripLine(&buf, c[0])]);
}

/// The length of a clock stamp at the start of a line, with its space.
/// A time of day may be marked `Z` (UTC): the serial console's driver
/// marks the kernel's stamps so until it knows the system's zone.
fn stampLen(line: []const u8) usize {
    if (line.len >= 13 and line[2] == ':' and line[5] == ':' and line[8] == '.' and (line[12] == ' ' or (line[12] == 'Z' and line.len >= 14 and line[13] == ' '))) {
        for ([_]usize{ 0, 1, 3, 4, 6, 7, 9, 10, 11 }) |i| if (!std.ascii.isDigit(line[i])) return 0;
        return if (line[12] == 'Z') 14 else 13;
    }
    if (line.len > 6 and line[0] == '+' and std.ascii.isDigit(line[1])) {
        if (std.mem.indexOfScalar(u8, line, ' ')) |sp| {
            if (sp >= 6 and line[sp - 4] == '.') return sp + 1;
        }
    }
    return 0;
}

/// Connect to a guest console's chardev and start reading it. The
/// chardev must be `server=on,wait=on`: a virtconsole with nobody
/// connected throws what the guest writes away (QEMU drops a console's
/// bytes it cannot send), and usersvc writes its login prompt once,
/// then waits for a line. Until 2026-12-11 flogin listened to node 2
/// only after node 1 had published, so when node 2 got to its prompt
/// first the prompt went to nobody and the drill hung on a console
/// driver correctly waiting for input. wait=on makes the order a fact;
/// the check below says so plainly if it is ever lost again.
fn listenConsole(spec: Spec, port: u16, log_path: []const u8, polls: *u64) !?*ConsoleTap {
    var fd: ?Io.net.Stream = null;
    for (0..300) |_| {
        fd = tcpConnect(port) catch {
            if (machinesGone()) break;
            sleepMs(100);
            polls.* += 1;
            continue;
        };
        break;
    }
    const sock = fd orelse {
        reportFailure(spec.name, "console socket never accepted", log_path);
        return null;
    };
    if (std.mem.indexOf(u8, readLog(log_path), "login prompts on") != null) {
        std.debug.print("[FAIL] {s}: the console was listened to only after the guest wrote its login prompt (lost)\n", .{spec.name});
        reportFailure(spec.name, "console listened to late", log_path);
        return null;
    }
    const tap = try gpa.create(ConsoleTap);
    tap.* = .{ .stream = sock };
    const th = try std.Thread.spawn(.{}, ConsoleTap.readerLoop, .{tap});
    th.detach();
    return tap;
}

/// Poll the console tap for a pattern; `ticks` are 100ms polls.
fn waitFor(tap: *ConsoleTap, pat: []const u8, ticks: u64, polls: *u64) bool {
    for (0..ticks) |_| {
        if (tap.contains(pat)) return true;
        if (machinesGone()) return tap.contains(pat);
        sleepMs(poll_ms);
        polls.* += 1;
    }
    return false;
}

const Verdict = struct { ok: bool, why: []const u8 = "" };

/// The layout checks every drill makes, at every text scale and screen
/// size (DESIGN, "Drills at the Pi's 1.0x"): a window made outside the
/// desktop's work area (`wf:`, the window frame's own check) and a
/// control painted narrower than its content (`gui: squeezed`, the
/// widget runtime's). The first such line, whole, or null.
fn layoutFault(content: []const u8) ?[]const u8 {
    for ([_][]const u8{ "wf: window outside the work area", "gui: squeezed " }) |key| {
        const at = std.mem.indexOf(u8, content, key) orelse continue;
        const sol = if (std.mem.lastIndexOfScalar(u8, content[0..at], '\n')) |nl| nl + 1 else 0;
        const eol = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
        return std.mem.trimEnd(u8, content[sol..eol], "\r");
    }
    return null;
}

/// Poll the log until pass markers appear, a failure marker appears, or the
/// timeout lapses.
fn watch(log_path: []const u8, spec: Spec, extra: ?[]const u8, polls: *u64) Verdict {
    var n: u64 = 0;
    while (true) {
        sleepMs(poll_ms);
        n += 1;
        polls.* += 1;

        const content = readLog(log_path);

        if (spec.panic_is_failure and std.mem.indexOf(u8, content, "KERNEL PANIC") != null) {
            return .{ .ok = false, .why = "kernel panic" };
        }
        if (std.mem.indexOf(u8, content, ": FAIL") != null) {
            return .{ .ok = false, .why = "test reported FAIL" };
        }
        if (spec.absent) |line| if (std.mem.indexOf(u8, content, line) != null) {
            return .{ .ok = false, .why = "a line that must not appear" };
        };
        if (layoutFault(content)) |line| {
            std.debug.print("[FAIL] {s}: {s}\n", .{ spec.name, line });
            return .{ .ok = false, .why = "a window or a control was laid out wrong (the line above)" };
        }
        const have_pass = std.mem.indexOf(u8, content, spec.pass) != null;
        const have_extra = extra == null or std.mem.indexOf(u8, content, extra.?) != null;
        const have_always = spec.always_extra == null or
            std.mem.indexOf(u8, content, spec.always_extra.?) != null;
        const have_extra2 = spec.extra2 == null or
            std.mem.indexOf(u8, content, spec.extra2.?) != null;
        const have_extra3 = spec.extra3 == null or
            std.mem.indexOf(u8, content, spec.extra3.?) != null;
        const have_extra4 = spec.extra4 == null or
            std.mem.indexOf(u8, content, spec.extra4.?) != null;
        const have_extra5 = spec.extra5 == null or
            std.mem.indexOf(u8, content, spec.extra5.?) != null;
        const have_extra6 = spec.extra6 == null or
            std.mem.indexOf(u8, content, spec.extra6.?) != null;
        const have_extra7 = spec.extra7 == null or
            std.mem.indexOf(u8, content, spec.extra7.?) != null;
        const have_extra8 = spec.extra8 == null or
            std.mem.indexOf(u8, content, spec.extra8.?) != null;
        const have_extra9 = spec.extra9 == null or
            std.mem.indexOf(u8, content, spec.extra9.?) != null;
        if (have_pass and have_extra and have_always and have_extra2 and have_extra3 and have_extra4 and have_extra5 and have_extra6 and have_extra7 and have_extra8 and have_extra9) return .{ .ok = true };

        if (overdue(spec, n)) {
            return .{ .ok = false, .why = if (gone_said) "QEMU exited" else "timeout" };
        }
    }
}

fn reportFailure(name: []const u8, why: []const u8, log_path: []const u8) void {
    std.debug.print("[FAIL] {s}: {s} (log: {s})\n", .{ name, why, log_path });
    // Not when the machine has gone: what answers on its QMP port then
    // is nobody, or another run's QEMU.
    if (fail_qmp) |q| if (!gone_said) dumpVcpus(q, name);
    const content = readLog(log_path);
    if (content.len == 0) return;
    var start = content.len;
    var lines: u32 = 0;
    while (start > 0 and lines < 15) {
        start -= 1;
        if (content[start] == '\n') lines += 1;
    }
    std.debug.print("------ last lines ------\n{s}\n------------------------\n", .{content[start..]});
    // A panic stops the drill wherever it stood, and the step's own words
    // are then only where it was: say the panic too, which the last
    // lines may not hold (a hang's dump runs on past it). Until
    // 2026-12-12 the aarch64 browser drill's 60 s hang deadline read as
    // "the redirect did not land on about.html".
    if (std.mem.indexOf(u8, content, "KERNEL PANIC: ")) |at| {
        const eol = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse content.len;
        std.debug.print("[note] {s}: the kernel panicked: {s}\n", .{ name, std.mem.trimEnd(u8, content[at + "KERNEL PANIC: ".len .. eol], "\r") });
    }
}

/// The QMP connection of the drill being driven, if any: a failure then
/// comes with every vCPU's registers (`info registers -a`), the one
/// view into a guest that went silent without a dump — a core spinning
/// with interrupts masked shows as a PC that never moves. Drivers set
/// it after connecting and clear it on the way out.
var fail_qmp: ?*Qmp = null;

fn dumpVcpus(q: *Qmp, name: []const u8) void {
    const reply = q.hmp("info registers -a") orelse {
        std.debug.print("[note] {s}: no vCPU registers (QMP did not answer)\n", .{name});
        return;
    };
    const path = std.fmt.allocPrint(gpa, check_dir ++ "/{s}-vcpus.txt", .{name}) catch return;
    // The reply is one JSON string: unescape its line breaks so the
    // file reads as the monitor printed it.
    var text: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < reply.len) : (i += 1) {
        if (reply[i] == '\\' and i + 1 < reply.len) {
            switch (reply[i + 1]) {
                'n' => text.append(gpa, '\n') catch return,
                'r' => {},
                't' => text.append(gpa, '\t') catch return,
                '"' => text.append(gpa, '"') catch return,
                '\\' => text.append(gpa, '\\') catch return,
                else => text.appendSlice(gpa, reply[i .. i + 2]) catch return,
            }
            i += 1;
        } else text.append(gpa, reply[i]) catch return;
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text.items }) catch {};
    // The per-core program counters inline; the rest is in the file.
    std.debug.print("------ vCPUs ({s}) ------\n", .{path});
    var it = std.mem.splitScalar(u8, text.items, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "CPU#") != null or std.mem.indexOf(u8, line, "PC=") != null or std.mem.indexOf(u8, line, "PSTATE=") != null) std.debug.print("{s}\n", .{std.mem.trim(u8, line, " \r")});
    }
}

/// A helper process of a drill (a fixture server): nothing it says is kept.
fn spawnHelper(argv: []const []const u8) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

// ------------------------------------------------ the drill's machines
//
// Every wait in a drill reads a serial log until a line shows or the
// spec's time is up. Until 2026-12-12 none of them asked whether the
// machine writing that log was still there. A QEMU that could not bind
// its QMP port (another `zig build check` started without `-Dlane` had
// it) exits at once with status 1, before it opens its serial file; the
// runner, still dialling the port, reached the OTHER run's QEMU and
// handshook with it; and the notices drills' step loop, which skipped a
// log it could not read (`orelse continue`) without looking at the
// clock, waited on a file that would never exist: 96 minutes, two
// zombie QEMUs, killed by hand. So a QEMU is started here, its stderr
// kept beside its log, and every wait asks `machinesGone` (through
// `overdue`): a machine that exited with an error, or every machine of
// the drill exited, ends the wait with what QEMU said. And before a
// drill starts, the ports of its slot must be free (`slotPortsBusy`).

const max_machines = 8;
/// The QEMUs of the drill this worker thread is running (a killed one
/// has `id == null` and is passed over). Heap-held, so a pointer here
/// outlives the frame that started it; reset as each drill begins.
threadlocal var machines: [max_machines]?*std.process.Child = @splat(null);
threadlocal var machine_err: [max_machines][]const u8 = @splat("");
/// The label of the drill this thread runs, for what a wait says when
/// its machine has gone.
threadlocal var drill_label: []const u8 = "";
/// A machine was seen gone: the next look at the log is the last (QEMU
/// wrote its last line before it exited, so one more read sees it all).
threadlocal var gone_seen = false;
/// That it had gone is said once per drill, not by every wait after it.
threadlocal var gone_said = false;

fn machinesReset(label: []const u8) void {
    machines = @splat(null);
    drill_label = label;
    gone_seen = false;
    gone_said = false;
}

/// Start a drill's QEMU: its stderr into `<log>-qemu.err` (the log named
/// by its `-serial file:`), and watched by `machinesGone` from here on.
fn startQemu(argv: []const []const u8) !*std.process.Child {
    var err_path: []const u8 = "";
    for (argv, 0..) |a, i| {
        if (i > 0 and std.mem.eql(u8, argv[i - 1], "-serial") and std.mem.startsWith(u8, a, "file:")) {
            const log = a["file:".len..];
            const stem = if (std.mem.endsWith(u8, log, ".log")) log[0 .. log.len - 4] else log;
            err_path = try std.fmt.allocPrint(gpa, "{s}-qemu.err", .{stem});
        }
    }
    const err_file: ?Io.File = if (err_path.len != 0) cwd.createFile(io, err_path, .{ .truncate = true }) catch null else null;
    defer if (err_file) |f| f.close(io);
    const child = try gpa.create(std.process.Child);
    child.* = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = if (err_file) |f| .{ .file = f } else .ignore,
    });
    for (&machines, &machine_err) |*m, *e| if (m.* == null or m.*.?.id == null) {
        m.* = child;
        e.* = if (err_file != null) err_path else "";
        break;
    };
    return child;
}

/// How a machine ended, if it has: its exit code, or the signal that
/// killed it. The process is left a zombie (`WNOWAIT`): `Child.kill`
/// reaps it as the drill unwinds, and a pid reaped here would be free
/// for reuse by the time that kill was sent.
const Ended = union(enum) { code: u8, signal: u32 };
fn machineEnded(c: *const std.process.Child) ?Ended {
    const pid = c.id orelse return null;
    const builtin = @import("builtin");
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var info: linux.siginfo_t = undefined;
            info.fields.common.first.piduid.pid = 0;
            const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
            if (linux.errno(rc) != .SUCCESS or info.fields.common.first.piduid.pid == 0) return null;
            const st = info.fields.common.second.sigchld.status;
            return if (info.code == @intFromEnum(linux.CLD.EXITED)) .{ .code = @truncate(@as(u32, @bitCast(st))) } else .{ .signal = @bitCast(st) };
        },
        .macos => {
            // <sys/wait.h>: P_PID 1, WNOHANG 1, WEXITED 4, WNOWAIT 0x20;
            // CLD_EXITED 1.
            const waitid = struct {
                extern "c" fn waitid(idtype: c_uint, id: c_uint, infop: *std.c.siginfo_t, options: c_int) c_int;
            }.waitid;
            var info: std.c.siginfo_t = undefined;
            info.pid = 0;
            if (waitid(1, @intCast(pid), &info, 0x1 | 0x4 | 0x20) != 0 or info.pid == 0) return null;
            return if (info.code == 1) .{ .code = @truncate(@as(u32, @bitCast(info.status))) } else .{ .signal = @bitCast(info.status) };
        },
        else => return null,
    }
}

/// Why this drill's machines can say no more, once that is so: one
/// exited with an error (a port it could not bind, a bad argument, a
/// crash), or every one of them has exited (a guest that powered off
/// without the line a wait is for will never write it). Null while
/// they run, and once more after they are first seen gone, so the wait
/// that asks reads the log once more first. Said once per drill, with
/// the end of what QEMU wrote to stderr.
fn machinesGone() bool {
    var live: usize = 0;
    var bad: ?usize = null;
    var bad_end: Ended = .{ .code = 0 };
    var any: ?usize = null;
    var any_end: Ended = .{ .code = 0 };
    for (machines, 0..) |m, i| {
        const c = m orelse continue;
        if (c.id == null) continue;
        const end = machineEnded(c) orelse {
            live += 1;
            continue;
        };
        if (any == null) {
            any = i;
            any_end = end;
        }
        const failed = switch (end) {
            .code => |x| x != 0,
            .signal => true,
        };
        if (failed and bad == null) {
            bad = i;
            bad_end = end;
        }
    }
    const which = bad orelse if (live == 0) any else null;
    const i = which orelse return false;
    if (!gone_seen) {
        gone_seen = true;
        return false;
    }
    if (gone_said) return true;
    gone_said = true;
    // The host tests' stderr is read as a failure's (HACKING.md).
    if (@import("builtin").is_test) return true;
    const end = if (bad != null) bad_end else any_end;
    var eb: [32]u8 = undefined;
    const how = switch (end) {
        .code => |x| std.fmt.bufPrint(&eb, "status {d}", .{x}) catch "?",
        .signal => |s| std.fmt.bufPrint(&eb, "signal {d}", .{s}) catch "?",
    };
    const said = if (machine_err[i].len != 0) readTail(machine_err[i], 600) else "";
    std.debug.print("[FAIL] {s}: QEMU exited ({s}) before the drill was done{s}{s}\n", .{
        drill_label,                                                                                      how,
        if (said.len != 0) "; it said: " else if (machine_err[i].len != 0) "; it said nothing (" else "", if (said.len != 0) said else if (machine_err[i].len != 0) machine_err[i] else "",
    });
    if (said.len == 0 and machine_err[i].len != 0) std.debug.print("       )\n", .{});
    if (std.mem.indexOf(u8, said, "Address already in use") != null)
        std.debug.print("       a port of this drill's slot was taken: another check run on this machine without -Dlane? (`ss -ltnp` names who holds it)\n", .{});
    return true;
}

/// The last `max` bytes of a small file, trimmed; "" when unreadable.
fn readTail(path: []const u8, max: usize) []const u8 {
    const data = cwd.readFileAlloc(io, path, gpa, .limited(1 << 20)) catch return "";
    const t = std.mem.trim(u8, data, " \r\n\t");
    return if (t.len > max) t[t.len - max ..] else t;
}

/// A wait's `n` polls are past the spec's time, or the drill's machines
/// are gone (`machinesGone`): either way, nothing more is coming.
/// The spec's time is what the drill takes with room; `load_slack_s`
/// more is for a host busy with other drills and builds, and keeps the
/// runner's patience past the kernel's own hang deadline (whose dump is
/// the better report).
const load_slack_s = 60;
fn overdue(spec: Spec, n: u64) bool {
    return n * poll_ms / 1000 > spec.timeout_s + load_slack_s or machinesGone();
}

/// The host ports a drill in this slot binds or dials (`hostPort`'s
/// offsets: the cluster's three, the shell's console and the login
/// drill's two after it, the forwards, QMP, the fabric login's hub).
const slot_port_offsets = [_]u16{ 1, 2, 3, 4, 5, 6, 9, 11, 13, 14 };

/// The first port of this slot something already listens on: another
/// run's QEMU, most likely (two runs without `-Dlane` share slots). A
/// listener of this run's own is gone by now, since a drill's QEMUs are
/// killed and reaped before the next drill in the slot starts.
fn slotPortsBusy() ?u16 {
    for (slot_port_offsets) |off| {
        const port = hostPort(off);
        const addr = Io.net.IpAddress.parse("127.0.0.1", port) catch continue;
        var server = addr.listen(io, .{ .reuse_address = true }) catch |e| switch (e) {
            error.AddressInUse => return port,
            else => continue,
        };
        server.deinit(io);
    }
    return null;
}

fn sleepMs(ms: u64) void {
    Io.sleep(io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// The machine, the console log and the kernel — by port. aarch64 boots
/// the raw Image with `-kernel` and takes `-append`; x86_64 boots an ELF
/// through OVMF and Limine from a directory QEMU presents as a FAT
/// volume, the boot arguments in that directory's limine.conf.
fn appendBase(args: *std.ArrayList([]const u8), log_path: []const u8, bin: []const u8, label: []const u8, append: ?[]const u8) !void {
    if (target_arch == .x86_64) return appendBaseX86(args, log_path, bin, label, append);
    try args.appendSlice(gpa, &.{
        "qemu-system-aarch64",
        "-machine",
        // A `+gicv2` row boots the same drill on a GICv2: no ITS, so
        // devices interrupt on INTx, and no ICH registers, so no guests.
        if (force_hvf) "virt,gic-version=3,iommu=smmuv3,accel=hvf,kernel-irqchip=off,its=on" else if (std.mem.endsWith(u8, label, "+gicv2")) "virt,gic-version=2,iommu=smmuv3,virtualization=on" else "virt,gic-version=3,iommu=smmuv3,virtualization=on",
        "-cpu",
        if (force_hvf) "host" else "cortex-a76",
        "-smp",
        "4",
        "-m",
        // A `+6g` row: RAM that reaches past 4 GB, which the frame
        // allocator hands out first.
        if (std.mem.endsWith(u8, label, "+6g")) "6G" else "512M",
        "-display",
        "none",
        "-nic",
        "none",
        "-device",
        "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
        "-serial",
        try std.fmt.allocPrint(gpa, "file:{s}", .{log_path}),
        "-kernel",
        bin,
    });
    if (append) |a| try args.appendSlice(gpa, &.{ "-append", a });
}

fn appendBaseX86(args: *std.ArrayList([]const u8), log_path: []const u8, bin: []const u8, label: []const u8, append: ?[]const u8) !void {
    const esp = try std.fmt.allocPrint(gpa, "{s}/esp-{s}", .{ check_dir, label });
    try cwd.createDirPath(io, try std.fmt.allocPrint(gpa, "{s}/EFI/BOOT", .{esp}));
    try cwd.copyFile(try std.fmt.allocPrint(gpa, "{s}/BOOTX64.EFI", .{limine_dir}), cwd, try std.fmt.allocPrint(gpa, "{s}/EFI/BOOT/BOOTX64.EFI", .{esp}), io, .{});
    try cwd.copyFile(bin, cwd, try std.fmt.allocPrint(gpa, "{s}/moss-kernel.elf", .{esp}), io, .{});
    {
        const f = try cwd.createFile(io, try std.fmt.allocPrint(gpa, "{s}/limine.conf", .{esp}), .{ .truncate = true });
        defer f.close(io);
        var wbuf: [512]u8 = undefined;
        var w = f.writer(io, &wbuf);
        try w.interface.print("timeout: 0\nserial: yes\n\n/moss\n    protocol: limine\n    path: boot():/moss-kernel.elf\n    cmdline: {s}\n", .{append orelse ""});
        try w.interface.flush();
    }
    // A scratch variable store per label: OVMF writes it.
    const vars = try std.fmt.allocPrint(gpa, "{s}/{s}-vars.fd", .{ check_dir, label });
    try cwd.copyFile(ovmf_vars, cwd, vars, io, .{});
    try args.appendSlice(gpa, &.{ "qemu-system-x86_64", "-machine", "q35" });
    if (!force_tcg) try args.appendSlice(gpa, &.{ "-accel", "kvm" });
    if (!require_kvm) try args.appendSlice(gpa, &.{ "-accel", "tcg" });
    try args.appendSlice(gpa, &.{
        "-cpu",
        "max",
        "-smp",
        "4",
        "-m",
        // A `+6g` row: RAM that reaches past 4 GB, which the frame
        // allocator hands out first. The guest node's row (`nodevm`)
        // asks the kernel for 128 MB of contiguous frames for the guest;
        // in 512 MB its one large region holds the kernel and its
        // archive (73 MB, the guest's archive inside), and a megabyte
        // more of archive (2026-12-11, the notices round 6) left less
        // than 128 MB of it free: `vm_create` said `no_space`. `vmnode` and `guest`
        // ask for the same guest and met the same wall three megabytes
        // of archive later (2026-12-13, binary downloads).
        // The browser's rows too: its desktop with three slow downloads
        // and a Save dialog open ran the 413 MB this machine has usable
        // out of frames once the keyboard's service and drill units
        // joined the image ("shm: refused 545 pages for gpusvc" with the
        // account at 78 of 128 MB: the frames, not the quota), and the
        // dialog that could not get a surface was "cancelled"
        // (2026-12-17, `browser+1x`, twice in a row). The `webbar` row is
        // the same desktop: at 512 MB its page stage was refused at open.
        // And `webpage`: its last step fills a page's document heap to
        // hear it say "out of memory", and that heap is 64 MB now; at
        // 512 MB the machine ran out of frames first ("no frame for a
        // .bss page") and the page died without the word (2026-12-18).
        // And every other row with a page (`web*`): `webexit` could not
        // get its page a pixel buffer for want of frames once pinned
        // layers and the layout region joined the image (2026-12-19).
        // And `guishell`: the whole desktop with Help's page open; once
        // layout had a region of its own the Pictures viewer found no
        // frame for a .bss page at 512 MB (x86_64, every run). A desktop
        // with a page wants more than 512 MB of machine: ROADMAP.
        // And `guishell` (the x86_64 1.5x row): its desktop left the
        // Pictures app under 1 MB of frames on main (244 MB free at boot,
        // the viewer's picture 2.1 MB touched); the pinned-layer round's
        // images took 1 MB more of the boot and the viewer died of "no
        // frame for a .bss page" as it drew (2026-12-18).
        if (std.mem.endsWith(u8, label, "+6g")) "6G" else if (std.mem.startsWith(u8, label, "nodevm") or std.mem.startsWith(u8, label, "vmnode") or std.mem.eql(u8, label, "guest") or std.mem.startsWith(u8, label, "browser") or std.mem.startsWith(u8, label, "web") or std.mem.startsWith(u8, label, "guishell")) "768M" else "512M",
        "-display",
        "none",
        "-monitor",
        "none",
        "-nic",
        "none",
        // The IOMMU first (QEMU wants it before the devices it fronts):
        // scalable mode with first-stage translation, so the domain's own
        // page tables are what devices walk.
        "-device",
        "intel-iommu,scalable-mode=on,fsts=on",
        "-device",
        "virtio-rng-pci,disable-legacy=on,iommu_platform=on",
        "-serial",
        try std.fmt.allocPrint(gpa, "file:{s}", .{log_path}),
        "-drive",
        try std.fmt.allocPrint(gpa, "if=pflash,format=raw,readonly=on,file={s}", .{ovmf_code}),
        "-drive",
        try std.fmt.allocPrint(gpa, "if=pflash,format=raw,file={s}", .{vars}),
        "-drive",
        try std.fmt.allocPrint(gpa, "format=raw,readonly=on,if=virtio,file=fat:ro:{s}", .{esp}),
    });
}

fn appendDisk(args: *std.ArrayList([]const u8), disk: []const u8) !void {
    try args.appendSlice(gpa, &.{
        "-drive",
        try std.fmt.allocPrint(gpa, "if=none,file={s},format=raw,id=hd", .{disk}),
        "-device",
        "virtio-blk-pci,disable-legacy=on,iommu_platform=on,drive=hd",
    });
}

/// A 64 MB disk with a GPT: a 2 MB boot partition and the rest for the
/// system, whose GUID is `sysvol_root`. Everything else zero, so the
/// key service finds no record and the filesystem no volume.
fn makeSysvolDisk(path: []const u8) !void {
    const parttable = @import("parttable");
    const sectors: u64 = (64 << 20) / 512;
    const first: u64 = 2048 + 4096;
    var img: parttable.Image = undefined;
    try parttable.build(&img, &.{
        .{ .type = parttable.type_boot, .id = @splat(0xb0), .first = 2048, .sectors = 4096, .name = parttable.named("boot") },
        .{ .type = parttable.type_moss, .id = parttable.parseGuid(sysvol_root).?, .first = first, .sectors = parttable.Place.lastUsable(sectors) - first + 1, .name = parttable.named("moss") },
    }, @splat(0xd1), sectors);
    const f = try cwd.createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.setLength(io, sectors * 512);
    try f.writePositionalAll(io, &img.protective, 0);
    try f.writePositionalAll(io, &img.primary, 512);
    try f.writePositionalAll(io, &img.entries, parttable.Place.primaryEntries() * 512);
    try f.writePositionalAll(io, &img.entries, parttable.Place.backupEntries(sectors) * 512);
    try f.writePositionalAll(io, &img.backup, parttable.Place.backupHeader(sectors) * 512);
}

const install_old_root = "01d01d01-01d0-41d0-81d0-01d01d01d01d";
const install_boot_sectors: u64 = 4096;
const install_kernel_len = 150_000;

/// The card's boot partition as the drill has it: a command line that
/// names the card's own system partition, and a "kernel" of a known
/// pattern placed after a run of unused clusters.
fn installBootImage() ![]u8 {
    const fat = @import("fat");
    const img = try gpa.alloc(u8, install_boot_sectors * 512);
    const kernel = try gpa.alloc(u8, install_kernel_len);
    for (kernel, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 9));
    fat.buildTest(img, &.{
        .{ .name = fat.shortName("cmdline.txt"), .bytes = "profile=serial interactive root=" ++ install_old_root ++ "\n" },
        .{ .name = fat.shortName("kernel8.img"), .bytes = kernel },
    }, 300);
    return img;
}

const update_cmdline = "profile=update unattended root=" ++ sysvol_root ++ "\n";
const updgui_cmdline = "profile=updgui unattended root=" ++ sysvol_root ++ "\n";
/// The update row's: flags for one boot, the standing `quiet` set
/// aside; and what the drill leaves.
const update_cmdline_once = "profile=update unattended root=" ++ sysvol_root ++ " debug=nvme once later:quiet\n";
const update_cmdline_after = "profile=update unattended root=" ++ sysvol_root ++ " debug=all once later:debug=net\n";

/// The update drill: see its Spec.
fn runUpdate(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const fat = @import("fat");
    const disk = try std.fmt.allocPrint(gpa, "{s}/{s}.img", .{ check_dir, spec.name });
    // The sysvol row's disk, with a boot partition as a card has it:
    // 4 KB clusters, two tables, a command line and an old kernel.
    try makeSysvolDisk(disk);
    const boot_bytes = 4096 * 512;
    const before = try gpa.alloc(u8, boot_bytes);
    const old_kernel = try gpa.alloc(u8, 40_000);
    @memset(old_kernel, 0x6f);
    fat.buildTestWith(before, &.{
        .{ .name = fat.shortName("cmdline.txt"), .bytes = if (spec.kind == .updgui) updgui_cmdline else if (std.mem.eql(u8, spec.name, "updkey")) update_cmdline else update_cmdline_once },
        .{ .name = fat.shortName("kernel8.img"), .bytes = old_kernel },
    }, 3, 8, 2);
    {
        const f = try cwd.openFile(io, disk, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, before, 2048 * 512);
    }

    // The update server's files: a manifest for this port's board and
    // the kernel it describes, and the script that answers a request.
    // The signed row's server also holds the manifest's signature by
    // the drill's key, a stranger's signature over the same bytes, and
    // an older manifest with a true signature.
    const updatesig = @import("updatesig");
    const keyed = std.mem.eql(u8, spec.name, "updkey");
    const board: []const u8 = if (target_arch == .x86_64) "pc" else "virt";
    const served = try gpa.alloc(u8, 300_000);
    for (served, 0..) |*b, i| b.* = @truncate(i *% 17 +% (i >> 7) +% @intFromBool(keyed));
    var served_sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(served, &served_sum, .{});
    const server_dir = try std.fmt.allocPrint(gpa, "{s}/{s}-server/{s}", .{ check_dir, spec.name, board });
    try cwd.createDirPath(io, server_dir);
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(gpa, "{s}/kernel8.img", .{server_dir}), .data = served });
    const manifest_fmt =
        \\{{
        \\  format: 1
        \\  board: "{s}"
        \\  version: "drill-{d}"
        \\  build: {d}
        \\  changes: ["the first thing that changed", "the second"]
        \\  files: [{{ name: "kernel8.img", size: {d}, sha256: "{s}" }}]
        \\}}
        \\
    ;
    const build_no: u64 = if (keyed) 7 else 5;
    const manifest = try std.fmt.allocPrint(gpa, manifest_fmt, .{ board, build_no, build_no, served.len, std.fmt.bytesToHex(served_sum, .lower) });
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(gpa, "{s}/manifest.msh", .{server_dir}), .data = manifest });
    if (keyed) {
        const old = try std.fmt.allocPrint(gpa, manifest_fmt, .{ board, 0, 0, served.len, std.fmt.bytesToHex(served_sum, .lower) });
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(gpa, "{s}/old.msh", .{server_dir}), .data = old });
        for ([_]struct { name: []const u8, seed: [32]u8, over: []const u8 }{
            .{ .name = "manifest.sig", .seed = updatesig.drill_seed, .over = manifest },
            .{ .name = "stranger.sig", .seed = updatesig.stranger_seed, .over = manifest },
            .{ .name = "old.sig", .seed = updatesig.drill_seed, .over = old },
        }) |sg| {
            const hex = updatesig.sign(sg.seed, sg.over) orelse return error.SignFailed;
            try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ server_dir, sg.name }), .data = try std.fmt.allocPrint(gpa, "{s}\n", .{&hex}) });
        }
    }
    try cwd.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(gpa, "{s}/{s}-serve.sh", .{ check_dir, spec.name }),
        .data =
        \\# One HTTP request on stdin, its answer on stdout: the file under $1.
        \\read -r method path version
        \\while IFS= read -r line; do [ "${line%?}" = "" ] && break; done
        \\f="$1$path"
        \\if [ -f "$f" ]; then
        \\  printf 'HTTP/1.1 200 OK\r\nContent-Length: %s\r\nConnection: close\r\n\r\n' "$(($(wc -c < "$f")))"
        \\  cat "$f"
        \\else
        \\  printf 'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'
        \\fi
        \\
        ,
    });

    if (!try runOnce(spec, bin, disk, 1, spec.extra, polls)) return false;
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-1.log", .{ check_dir, spec.name });
    if (spec.kind == .updgui) {
        // The window's own lines were waited for; the service says it
        // took an unsigned update, as the serial row's does.
        for ([_][]const u8{
            "softupdate: offered drill-5",
            "sysupdate: this image takes UNSIGNED updates",
        }) |want| {
            if (std.mem.indexOf(u8, readLog(log1), want) == null) return sfail(spec, log1, try std.fmt.allocPrint(gpa, "the log lacks: {s}", .{want}));
        }
    } else if (keyed) {
        for ([_][]const u8{
            "sysupdate: updates signed by key ",
            "updkey: check: moss dev is running; drill-7 is available",
            "signed by this system's update key",
            "updkey: refused an unsigned manifest: the update is not signed, and this system takes signed updates only",
            "updkey: refused a signature that is not one: the update's signature is not a signature",
            "updkey: refused a stranger's signature: the update is not signed by this system's update key; nothing of it was read",
            "updkey: refused another image under a signed manifest: a file is not the size the manifest gives",
        }) |want| {
            if (std.mem.indexOf(u8, readLog(log1), want) == null) return sfail(spec, log1, try std.fmt.allocPrint(gpa, "the log lacks: {s}", .{want}));
        }
    } else {
        // The image built without a key says so, of itself and of each
        // update it takes.
        for ([_][]const u8{
            "update: applied drill-2, sha256 ",
            "update: an update server is given as http://HOST:PORT, bare or in double quotes; this is not one: 'http://10.0.2.100:9002'",
            "sysupdate: this image takes UNSIGNED updates",
            "NOT signed: this system takes unsigned updates, and nobody vouches for this one",
            "sysupdate: drill-5 (NOT signed) is on the boot partition",
        }) |want| {
            if (std.mem.indexOf(u8, readLog(log1), want) == null) return sfail(spec, log1, try std.fmt.allocPrint(gpa, "the log lacks: {s}", .{want}));
        }
    }

    const bytes = try cwd.readFileAlloc(io, disk, gpa, .limited(128 << 20));
    const part = bytes[2048 * 512 ..][0..boot_bytes];
    var mem: fat.MemDev = .{ .bytes = part };
    const vol = fat.parse(part[0..512]) orelse return sfail(spec, log1, "the boot partition is no longer FAT32");
    const kernel = fat.locate(mem.dev(), &vol, &fat.shortName("kernel8.img")) catch return sfail(spec, log1, "the boot partition has no kernel image");
    const got = try gpa.alloc(u8, kernel.file.size);
    fat.readAll(mem.dev(), &vol, kernel.file, got) catch return sfail(spec, log1, "the kernel image's chain does not read");
    // The last update applied was the server's: that kernel, to the byte.
    if (!std.mem.eql(u8, got, served)) return sfail(spec, log1, "the kernel image on the boot partition is not the one the server offered");
    // The command line as it was, the tables the same as each other,
    // and no cluster left marked used that no file owns.
    const cmd = fat.locate(mem.dev(), &vol, &fat.shortName("cmdline.txt")) catch return sfail(spec, log1, "the command line is gone");
    const cmd_bytes = try gpa.alloc(u8, cmd.file.size);
    fat.readAll(mem.dev(), &vol, cmd.file, cmd_bytes) catch return sfail(spec, log1, "the command line does not read");
    // No update changes it; the update row's script set flags in it,
    // and every word that is the system's is as it was.
    if (!std.mem.eql(u8, cmd_bytes, if (spec.kind == .updgui) updgui_cmdline else if (keyed) update_cmdline else update_cmdline_after)) return sfail(spec, log1, "the command line is not the one expected");
    const table = vol.fat_sectors * 512;
    if (!std.mem.eql(u8, part[vol.reserved * 512 ..][0..table], part[(vol.reserved + vol.fat_sectors) * 512 ..][0..table])) return sfail(spec, log1, "the two tables differ");
    var used: u64 = 0;
    for (2..vol.clusters() + 2) |c| {
        const e = vol.fatEntry(@intCast(c));
        if (fat.entryAt(part[e.sector * 512 ..][0..512], e.offset) != 0) used += 1;
    }
    const cluster_bytes = vol.sectors_per_cluster * 512;
    const want = 2 + (got.len + cluster_bytes - 1) / cluster_bytes; // the root directory, the command line, the kernel
    if (used != want) return sfail(spec, log1, "clusters are marked used that no file owns");
    return true;
}

const trial_cmdline = "profile=trial unattended root=" ++ sysvol_root ++ "\n";

/// The boot partition's cmdline.txt, as the firmware would read it.
fn readCmdline(disk: []const u8) ![]const u8 {
    const fat = @import("fat");
    const boot_bytes = 4096 * 512;
    const bytes = try cwd.readFileAlloc(io, disk, gpa, .limited(128 << 20));
    const part = bytes[2048 * 512 ..][0..boot_bytes];
    var mem: fat.MemDev = .{ .bytes = part };
    const vol = fat.parse(part[0..512]) orelse return error.NotFat;
    const cmd = try fat.locate(mem.dev(), &vol, &fat.shortName("cmdline.txt"));
    const out = try gpa.alloc(u8, cmd.file.size);
    try fat.readAll(mem.dev(), &vol, cmd.file, out);
    return out;
}

/// The one-boot trial drill: three boots of one disk, each started
/// with what its boot partition's cmdline.txt says (the runner is the
/// Pi's firmware here). Boot 1 names no trial: the dummy trial unit is
/// not started, and the script asks `boot-flags-next "try=dummy"`.
/// Boot 2 says `try=dummy once`: the update service puts the standing
/// line back, then init starts the trial. Boot 3 is the standing line
/// again: no trial.
fn runTrial(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const fat = @import("fat");
    const disk = try std.fmt.allocPrint(gpa, "{s}/{s}.img", .{ check_dir, spec.name });
    try makeSysvolDisk(disk);
    const boot_bytes = 4096 * 512;
    const before = try gpa.alloc(u8, boot_bytes);
    const old_kernel = try gpa.alloc(u8, 40_000);
    @memset(old_kernel, 0x6f);
    fat.buildTestWith(before, &.{
        .{ .name = fat.shortName("cmdline.txt"), .bytes = trial_cmdline },
        .{ .name = fat.shortName("kernel8.img"), .bytes = old_kernel },
    }, 3, 8, 2);
    {
        const f = try cwd.openFile(io, disk, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, before, 2048 * 512);
    }
    const not_named = "init: a trial, not started: this boot's arguments do not name it (try=NAME): trial-dummy";
    var s1 = spec;
    s1.always_extra = not_named;
    s1.extra2 = "trial: boot 1: refused as standing: try=NAME is for the next boot only";
    s1.absent = "hvs: the display driver";
    if (!try runOnce(s1, bin, disk, 1, "trial: boot 1: the next boot is to try the dummy, once", polls)) return false;
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-1.log", .{ check_dir, spec.name });
    const line1 = readCmdline(disk) catch return sfail(spec, log1, "the boot partition's cmdline.txt does not read");
    const want1 = "profile=trial unattended root=" ++ sysvol_root ++ " try=dummy once\n";
    if (!std.mem.eql(u8, line1, want1)) return sfail(spec, log1, try std.fmt.allocPrint(gpa, "after boot 1 cmdline.txt is: {s}", .{line1}));

    var s2 = spec;
    s2.append = std.mem.trim(u8, line1, "\n");
    s2.always_extra = "init: TRIAL for this boot only (try= with `once`; the standing arguments are back on the disk): starting unit trial-dummy";
    s2.extra2 = "hvs: the display driver, on the software model";
    s2.extra3 = "sysupdate: the last boot's flags were for it alone; cmdline.txt has the standing ones again";
    if (!try runOnce(s2, bin, disk, 2, "trial: boot 2: the trial ran once, and the standing flags are back", polls)) return false;
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-2.log", .{ check_dir, spec.name });
    // The standing line was back on the disk before the trial started.
    const all2 = readLog(log2);
    const settled_at = std.mem.indexOf(u8, all2, "sysupdate: the last boot's flags were for it alone") orelse return sfail(spec, log2, "the flags were not put back");
    const trial_at = std.mem.indexOf(u8, all2, "hvs: the display driver, on the software model") orelse return sfail(spec, log2, "the trial did not run");
    if (trial_at < settled_at) return sfail(spec, log2, "the trial started before the standing flags were back on the disk");
    const line2 = readCmdline(disk) catch return sfail(spec, log2, "the boot partition's cmdline.txt does not read");
    if (!std.mem.eql(u8, line2, trial_cmdline)) return sfail(spec, log2, try std.fmt.allocPrint(gpa, "after boot 2 cmdline.txt is: {s}", .{line2}));

    var s3 = spec;
    s3.append = std.mem.trim(u8, line2, "\n");
    s3.always_extra = not_named;
    s3.absent = "hvs: the display driver";
    return runOnce(s3, bin, disk, 3, "trial: boot 3: not tried again", polls);
}

/// The standing display drill: four boots of one disk (the marker's
/// volume), the compositor presenting through the standing display's
/// driver on the model (`hvsfake-stand`, `display: flip`, `guard:
/// state/display/unconfirmed.msh`), each ended by pressing flip-drill's
/// button twelve times.
/// 1. `display=firmware`: the driver is not started, by the boot's own
///    choice, and says nothing.
/// 2. No display word: the standing display. No keep question; its
///    flips confirmed with no person and the marker removed; a compact
///    log: none of the trial's watch, marked lines, per-list dumps or
///    5-second costs, and no line cut.
/// 3. `flipstandfail`: the same guard, a model whose counter stops
///    before the flips can be confirmed: reverted, said to the
///    administrators, and the marker stays.
/// 4. The standing profile again: init finds the marker and does not
///    start the driver, says so in the log and posts it (as `init`).
fn runFlipStand(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk = try std.fmt.allocPrint(gpa, "{s}/{s}.img", .{ check_dir, spec.name });
    try makeDisk(disk);

    var s1 = spec;
    s1.append = "profile=flipstand display=firmware";
    s1.always_extra = "init: not started: this boot's arguments choose display=firmware, and the unit is display flip: hvsfake-stand";
    s1.absent = "hvs: the display driver";
    if (!try runOnce(s1, bin, disk, 1, "flip: done count=12", polls)) return false;

    var s2 = spec;
    s2.always_extra = "hvs: the display driver, standing, on the software model: its reads confined by iommu@5200";
    s2.extra2 = "; the standing display, no keep question";
    s2.extra3 = "hvs: the unconfirmed marker is written (state/display/unconfirmed.msh)";
    s2.extra4 = "hvs: DMA confined by iommu@5200 (at this driver's ask)";
    s2.extra5 = "hvs: adopted the firmware's pipeline: channel ";
    s2.extra6 = "gpu: 32 bits a pixel through the flips";
    s2.extra7 = "hvs: the pointer's plane runs with no error bits";
    s2.absent = "gpu: keep this display?";
    if (!try runOnce(s2, bin, disk, 2, "flip: done count=12", polls)) return false;
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-2.log", .{ check_dir, spec.name });
    {
        const all = readLog(log2);
        const confirmed = std.mem.indexOf(u8, all, "hvs: confirmed: flips running ") orelse return sfail(spec, log2, "the standing display never confirmed its flips");
        const line_end = std.mem.indexOfScalarPos(u8, all, confirmed, '\n') orelse all.len;
        const line = all[confirmed..line_end];
        if (std.mem.indexOf(u8, line, " at xrgb8888, ") == null) return sfail(spec, log2, "the flips were confirmed at another format than 32 bits");
        if (std.mem.indexOf(u8, line, ", 0 refusals; state/display/unconfirmed.msh removed") == null) return sfail(spec, log2, "the confirmation did not remove the marker with no refusal");
        // Quiet: the trial's instrumentation is the debug level's.
        for ([_][]const u8{ "hvs: watch during the trial", "hvs: flips: ", "gpu: flips: ", "hvs: vblank: 1 interrupts", "hvs: FIRST FLIP", "hvs: FIRST WRITE", "hvs: list ", "hvs: vblank: pixelvalve", " (cut)", "a line too long to log", "hvs: KEPT", "STANDING DISPLAY" }) |quiet| {
            if (std.mem.indexOf(u8, all, quiet) != null) return sfail(spec, log2, try std.fmt.allocPrint(gpa, "the standing display said what it keeps quiet: {s}", .{quiet}));
        }
        // Compact: the start, the grants, the vertical blank, the
        // confirmation and the pointer, not the trial's hundreds.
        const said = countOccurrences(all, "hvs: ");
        if (said > 24) return sfail(spec, log2, try std.fmt.allocPrint(gpa, "the standing display said {d} hvs: lines (a compact set is under 25)", .{said}));
    }

    var s3 = spec;
    s3.append = "profile=flipstandfail";
    s3.always_extra = "hvs: STANDING DISPLAY REVERTED (the channel's frame counter stopped for half a second)";
    s3.extra2 = "hvs: the flips were never confirmed; state/display/unconfirmed.msh stays: the next boot starts no display driver until it is removed";
    s3.extra3 = "noticehub: #";
    s3.extra4 = "gpu: back on the screen as before (the driver put the firmware's picture back";
    s3.absent = "hvs: confirmed:";
    if (!try runOnce(s3, bin, disk, 3, "flip: done count=12", polls)) return false;
    const log3 = try std.fmt.allocPrint(gpa, "{s}/{s}-3.log", .{ check_dir, spec.name });
    if (std.mem.indexOf(u8, readLog(log3), " from hvsfake-standfail (admins, ") == null) return sfail(spec, log3, "the revert was not posted to the administrators");

    var s4 = spec;
    s4.always_extra = "init: NOT STARTED: its last start was never confirmed (its guard file is still there): hvsfake-stand";
    s4.extra2 = "init:   remove the file to start it again (at the machine's shell, rm and the path): state/display/unconfirmed.msh";
    s4.extra3 = "init:   meanwhile the firmware's display is used.";
    s4.extra4 = "noticehub: #";
    s4.absent = "hvs: the display driver";
    if (!try runOnce(s4, bin, disk, 4, "flip: done count=12", polls)) return false;
    const log4 = try std.fmt.allocPrint(gpa, "{s}/{s}-4.log", .{ check_dir, spec.name });
    if (std.mem.indexOf(u8, readLog(log4), " from init (admins, ") == null) return sfail(spec, log4, "init did not post the unit it left down to the administrators");
    return true;
}

/// One boot of the standing display drill: the window up, the boot's
/// own line waited for, then flip-drill's button pressed to its end.
fn flipstandDrive(spec: Spec, log_path: []const u8, polls: *u64, run_no: u32) !bool {
    if (!try waitLogN(log_path, "gui: ready", 1, "the window never rendered", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    switch (run_no) {
        1 => if (!try waitLogN(log_path, "init: not started: this boot's arguments choose display=firmware", 1, "the display=firmware boot did not decline the driver", spec, polls)) return false,
        2 => {
            if (!try waitLogN(log_path, "hvs: confirmed: flips running ", 1, "the standing display never confirmed its flips", spec, polls)) return false;
            // The pointer's plane, as at a trial: tried at the first move.
            if (!moveScanout(&q, 640, 512)) return sfail(spec, log_path, "move the pointer");
            if (!try waitLogN(log_path, "hvs: the pointer's plane runs with no error bits", 1, "the driver never saw the pointer's plane run", spec, polls)) return false;
        },
        3 => if (!try waitLogN(log_path, "hvs: STANDING DISPLAY REVERTED", 1, "the standing display did not revert when its counter stopped", spec, polls)) return false,
        else => if (!try waitLogN(log_path, "init: NOT STARTED: its last start was never confirmed", 1, "init started the driver with its guard file there", spec, polls)) return false,
    }
    var input = GuiInput{ .q = &q, .spec = spec, .log_path = log_path, .polls = polls };
    if (!try input.settled()) return false;
    for (0..11) |_| {
        sleepMs(300);
        if (!try input.key("ret")) return false;
    }
    sleepMs(300);
    if (!q.sendKey("ret")) return sfail(spec, log_path, "press the button the last time");
    return true;
}

/// A present timed to the frame and the interrupt's sleep: two boots of
/// one disk, the compositor presenting through the standing display (hvsflip)'s
/// configuration on the model (`hvsfake-late`: standing, the frame
/// clock offered, the interrupt asleep while idle, and the model's HVS
/// taking `lptrs` 4 ms before its interrupt).
/// 1. `fliplate`: presents timed to the frame while a window is
///    dragged, some made and the first ones missed (each a frame late,
///    whole: the screen checks find nothing stale), the margin widened;
///    the interrupt asleep after the drag, woken by the next flip, which
///    is seen at the blank after it; nothing reverts.
/// 2. `fliplatelost`: its pixel valve silent at the first wake: the
///    vertical blank lost while one is expected reverts, said, posted.
/// The board-free half of the "no frame clock" case is flipbare's and
/// flipstand's: their drivers offer none, and the compositor says so.
fn runFlipLate(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const disk = try std.fmt.allocPrint(gpa, "{s}/{s}.img", .{ check_dir, spec.name });
    try makeDisk(disk);

    var s1 = spec;
    s1.always_extra = "hvs: the frame clock is offered to the compositor";
    s1.extra2 = "gpu: presents timed to the frame: the display driver offers its frame clock";
    s1.extra3 = "hvs: the vertical blank's interrupt sleeps after 500 ms with nothing asked, once the flips are confirmed";
    s1.extra4 = "gpu: a present timed to the frame missed its blank (shown a frame later, whole)";
    s1.extra5 = "gfx: verify flip clean";
    s1.extra6 = "hvs: vblank: awake again for ";
    s1.absent = "gfx: verify flip STALE";
    if (!try runOnce(s1, bin, disk, 1, "flip: done count=12", polls)) return false;
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-1.log", .{ check_dir, spec.name });
    {
        const all = readLog(log1);
        for ([_][]const u8{ "STANDING DISPLAY REVERTED", "(WRONG,", "gpu: back on the" }) |bad| {
            if (std.mem.indexOf(u8, all, bad) != null) return sfail(spec, log1, try std.fmt.allocPrint(gpa, "the timed presents' boot said: {s}", .{bad}));
        }
        // What the timing came to, summed over its lines.
        var made: u32 = 0;
        var missed: u32 = 0;
        var widened: u32 = 0;
        var rest = all;
        while (std.mem.indexOf(u8, rest, "gpu: flips: paced: ")) |at| {
            const line_end = std.mem.indexOfScalarPos(u8, rest, at, '\n') orelse rest.len;
            const line = rest[at..line_end];
            made += parseAfter(line, " presents, ") orelse 0;
            missed += parseAfter(line, " made the blank, ") orelse 0;
            widened += parseAfter(line, "(widened ") orelse 0;
            rest = rest[line_end..];
        }
        if (made < 5) return sfail(spec, log1, try std.fmt.allocPrint(gpa, "only {d} timed presents made their blank", .{made}));
        if (missed == 0 or widened == 0) return sfail(spec, log1, "no timed present missed its blank and widened the margin (the model's HVS takes lptrs 4 ms early)");
    }

    var s2 = spec;
    s2.append = "profile=fliplatelost debug=gfx,hvsfake-latelost";
    s2.always_extra = "hvs: STANDING DISPLAY REVERTED (the pixel valve's vertical blank interrupt stopped coming";
    s2.extra2 = "hvs: vblank: awake again for ";
    s2.extra3 = "gpu: back on the screen as before (the driver put the firmware's picture back";
    s2.extra4 = "noticehub: #";
    s2.extra5 = "hvs: confirmed: flips running ";
    if (!try runOnce(s2, bin, disk, 2, "flip: done count=12", polls)) return false;
    const log2 = try std.fmt.allocPrint(gpa, "{s}/{s}-2.log", .{ check_dir, spec.name });
    if (std.mem.indexOf(u8, readLog(log2), " from hvsfake-latelost (admins, ") == null) return sfail(spec, log2, "the revert was not posted to the administrators");
    return true;
}

/// The first flip after a wake, seen taken (`hvs: vblank sleep:`'s last
/// three counts: at the 1st, 2nd, 3rd or later blank after its write).
fn wakeFlipSeen(content: []const u8) bool {
    var rest = content;
    const key = "the first flip after a wake seen at the 1st/2nd/3rd+ vertical blank ";
    while (std.mem.indexOf(u8, rest, key)) |at| {
        const r = rest[at + key.len ..];
        var it = std.mem.tokenizeAny(u8, r, "/\n");
        var sum: u32 = 0;
        for (0..3) |_| sum += std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
        if (sum != 0) return true;
        rest = r;
    }
    return false;
}

/// One boot of the timed presents' drill: see runFlipLate.
fn fliplateDrive(spec: Spec, log_path: []const u8, polls: *u64, run_no: u32) !bool {
    if (!try waitLogN(log_path, "gui: ready", 1, "the window never rendered", spec, polls)) return false;
    var q = qmpConnect(qmpPort()) catch {
        reportFailure(spec.name, "could not reach QEMU's QMP port", log_path);
        return false;
    };
    defer q.close();
    fail_qmp = &q;
    defer fail_qmp = null;
    if (!try waitLogN(log_path, "hvs: confirmed: flips running ", 1, "the flips were never confirmed", spec, polls)) return false;
    var input = GuiInput{ .q = &q, .spec = spec, .log_path = log_path, .polls = polls };
    if (run_no == 1) {
        if (!try waitLogN(log_path, "gpu: presents timed to the frame", 1, "the compositor did not take the driver's frame clock", spec, polls)) return false;
        if (!moveScanout(&q, 640, 512)) return sfail(spec, log_path, "move the pointer");
        if (!try waitLogN(log_path, "hvs: the pointer's plane runs with no error bits", 1, "the driver never saw the pointer's plane run", spec, polls)) return false;
        // A window dragged by its titlebar, a move every 15 ms: a frame
        // owed nearly every frame, each timed to the frame.
        const dots = parseDot(readLog(log_path), "max=") orelse return sfail(spec, log_path, "find the window's titlebar (gui: dots)");
        const fx = dots[0] + 80;
        const fy = dots[1];
        const ax = struct {
            fn f(v: i64, span: u64) u32 {
                return @intCast(@as(u64, @intCast(v)) * 32768 / span);
            }
        }.f;
        if (!q.sendPointer(ax(fx, scanout_w), ax(fy, scanout_h))) return sfail(spec, log_path, "move to the titlebar");
        sleepMs(100);
        if (!q.sendClick(true)) return sfail(spec, log_path, "press the titlebar");
        const steps: i64 = 80;
        var i: i64 = 1;
        while (i <= steps) : (i += 1) {
            const dx: i64 = if (i <= steps / 2) 4 * i else 4 * (steps - i);
            if (!q.sendPointer(ax(@as(i64, fx) + dx, scanout_w), ax(@as(i64, fy) + @divTrunc(dx, 2), scanout_h))) return sfail(spec, log_path, "drag the window");
            sleepMs(15);
        }
        sleepMs(200);
        if (!q.sendClick(false)) return sfail(spec, log_path, "let go of the titlebar");
        if (!try waitLogN(log_path, "gpu: flips: a window dragged: ", 1, "the compositor gave no account of the drag", spec, polls)) return false;
        // Idle: the interrupt sleeps (counted from before, so the sleep
        // waited for is one after the drag).
        const asleep = "hvs: vblank: asleep: nothing asked of the display";
        const before = countOccurrences(readLog(log_path), asleep);
        if (!try waitLogN(log_path, asleep, before + 1, "the interrupt did not sleep after the drag", spec, polls)) return false;
        // The next flip (the button's render) wakes it and is seen.
        if (!try input.settled()) return false;
        if (!try input.key("ret")) return false;
        var n: u64 = 0;
        while (!wakeFlipSeen(readLog(log_path))) {
            sleepMs(poll_ms);
            n += 1;
            polls.* += 1;
            if (overdue(spec, n)) return sfail(spec, log_path, "the first flip after the interrupt's wake was not seen taken");
        }
    } else {
        if (!try waitLogN(log_path, "hvs: vblank: asleep: nothing asked of the display", 1, "the interrupt did not sleep", spec, polls)) return false;
        if (!try input.settled()) return false;
        if (!try input.key("ret")) return false;
        if (!try waitLogN(log_path, "hvs: STANDING DISPLAY REVERTED", 1, "the vertical blank lost at the wake did not revert", spec, polls)) return false;
    }
    for (0..10) |_| {
        sleepMs(300);
        if (!try input.key("ret")) return false;
    }
    sleepMs(300);
    if (!q.sendKey("ret")) return sfail(spec, log_path, "press the button the last time");
    return true;
}

/// The installer drill: see its Spec.
fn runInstall(spec: Spec, bin: []const u8, polls: *u64) !bool {
    const parttable = @import("parttable");
    const fat = @import("fat");
    const drive = try std.fmt.allocPrint(gpa, "{s}/{s}.img", .{ check_dir, spec.name });
    const card = try std.fmt.allocPrint(gpa, "{s}.sd", .{drive});

    // The drive: another system's table (the sysvol row's), and
    // something where the new system partition will start.
    try makeSysvolDisk(drive);
    const junk = try gpa.alloc(u8, 1 << 20);
    @memset(junk, 0xa5);
    {
        const f = try cwd.openFile(io, drive, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, junk, (2048 + install_boot_sectors) * 512);
    }
    // The card: 4 GB (sparse; see the blk row), a GPT, the boot
    // partition above and a system partition after it.
    const boot_img = try installBootImage();
    {
        const sectors: u64 = (4 << 30) / 512;
        const first = 2048 + install_boot_sectors;
        var img: parttable.Image = undefined;
        try parttable.build(&img, &.{
            .{ .type = parttable.type_boot, .id = @splat(0xb0), .first = 2048, .sectors = install_boot_sectors, .name = parttable.named("boot") },
            .{ .type = parttable.type_moss, .id = parttable.parseGuid(install_old_root).?, .first = first, .sectors = 65536, .name = parttable.named("moss") },
        }, @splat(0xd2), sectors);
        const f = try cwd.createFile(io, card, .{ .truncate = true });
        defer f.close(io);
        try f.setLength(io, sectors * 512);
        try f.writePositionalAll(io, &img.protective, 0);
        try f.writePositionalAll(io, &img.primary, 512);
        try f.writePositionalAll(io, &img.entries, parttable.Place.primaryEntries() * 512);
        try f.writePositionalAll(io, &img.entries, parttable.Place.backupEntries(sectors) * 512);
        try f.writePositionalAll(io, &img.backup, parttable.Place.backupHeader(sectors) * 512);
        try f.writePositionalAll(io, boot_img, 2048 * 512);
    }

    if (!try runOnce(spec, bin, drive, 1, spec.extra, polls)) return false;
    const log1 = try std.fmt.allocPrint(gpa, "{s}/{s}-1.log", .{ check_dir, spec.name });

    // What the drive holds now, read from the host.
    const bytes = try cwd.readFileAlloc(io, drive, gpa, .limited(128 << 20));
    const sectors = bytes.len / 512;
    const header = parttable.readHeader(bytes[512..1024], 1, sectors) orelse return sfail(spec, log1, "the drive has no table after the installation");
    const at = header.entries_at * 512;
    const table = parttable.readEntries(&header, bytes[at..][0 .. header.sectorsToRead() * 512]) orelse return sfail(spec, log1, "the drive's table does not read");
    const boot_part = table[0] orelse return sfail(spec, log1, "the drive has no boot partition");
    const system = table[1] orelse return sfail(spec, log1, "the drive has no system partition");
    if (boot_part.kind() != .boot or boot_part.first != 2048 or boot_part.sectors != install_boot_sectors) return sfail(spec, log1, "the drive's boot partition is not the card's size at 1 MB");
    if (system.kind() != .moss or system.first != 2048 + install_boot_sectors) return sfail(spec, log1, "the drive's system partition is not after its boot partition");
    const root = parttable.guidText(system.id);
    if (std.mem.eql(u8, &root, sysvol_root) or std.mem.eql(u8, &root, install_old_root)) return sfail(spec, log1, "the new system partition has an old one's identity");
    if (std.mem.indexOf(u8, readLog(log1), &root) == null) return sfail(spec, log1, "the installer reported another partition than it wrote");

    // The copy: everything in use, the same, but for the command line,
    // which names the new system partition and is otherwise unchanged.
    const copy = bytes[2048 * 512 ..][0 .. install_boot_sectors * 512];
    const vol = fat.parse(copy[0..512]) orelse return sfail(spec, log1, "the copied boot partition is not FAT32");
    const root_dir = copy[vol.clusterSector(vol.root_cluster) * 512 ..][0..512];
    const cmd = switch (fat.findInSector(root_dir, &fat.shortName("cmdline.txt"))) {
        .found => |f| f,
        else => return sfail(spec, log1, "the copy has no cmdline.txt"),
    };
    const cmd_at = vol.clusterSector(cmd.cluster) * 512;
    const want_cmd = try std.fmt.allocPrint(gpa, "profile=serial interactive root={s}\n", .{root});
    if (!std.mem.eql(u8, copy[cmd_at..][0..cmd.size], want_cmd)) return sfail(spec, log1, "the copy's command line does not name the new system partition");
    const kernel = switch (fat.findInSector(root_dir, &fat.shortName("kernel8.img"))) {
        .found => |f| f,
        else => return sfail(spec, log1, "the copy has no kernel"),
    };
    const kernel_at = vol.clusterSector(kernel.cluster) * 512;
    if (!std.mem.eql(u8, copy[kernel_at..][0..kernel.size], boot_img[kernel_at..][0..kernel.size])) return sfail(spec, log1, "the copied kernel differs");
    if (!std.mem.eql(u8, copy[0..cmd_at], boot_img[0..cmd_at])) return sfail(spec, log1, "the copy's tables or directory differ");
    // Blank where the system partition starts (the runner put 1 MB of
    // 0xa5 there).
    for (bytes[system.first * 512 ..][0 .. 1 << 20]) |b| {
        if (b != 0) return sfail(spec, log1, "the new system partition's start was not blanked");
    }

    // And the drive boots: found by its new GUID, given a key record,
    // formatted, the fs drill run on it.
    var second = spec;
    second.append = try std.fmt.allocPrint(gpa, "profile=fs unattended root={s}", .{root});
    second.always_extra = "alice: v2 ops verified";
    second.extra2 = "init: the system partition named at boot is on nvme-parts";
    return runOnce(second, bin, drive, 2, "sysvol: a new key record written", polls);
}

/// A fresh scratch disk — unless MOSS_KEEP_DISK is set and one exists,
/// for running a drill against a disk with history (a persisted
/// `run-gui` disk copied in, to reproduce what only an old volume shows).
fn makeDisk(path: []const u8) !void {
    if (keep_disk) {
        if (cwd.access(io, path, .{})) |_| return else |_| {}
    }
    const f = try cwd.createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    // 64 MB: the program store (the page domain's image is 14 MB with the
    // script engine in it, the shell's 14) plus the web drill's two 4 MB
    // streamed downloads and the rest of state/. It was 32 MB until
    // 2026-12-11, when a session's home (as large as the volume, with no
    // limit of its own) began saying it was 92% full: so it was.
    try f.setLength(io, 64 * 1024 * 1024);
}

/// Exercise live mode changes through the real Settings controls, including
/// compositor-owned expiry with no input and a confirmed round trip.
fn outputSettingsDrive(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    // Keep an existing terminal alive while the output and desktop resize.
    const terminal = parseDockItem(readLog(log_path), 3) orelse return sfail(spec, log_path, "parse the Terminal pill");
    if (!clickScanout(q, terminal[0], terminal[1])) return sfail(spec, log_path, "click the Terminal pill");
    if (!try waitLogN(log_path, "term: grid", 1, "terminal did not open for output resize", spec, polls)) return false;
    if (!try waitLogN(log_path, "term: fonts frame=true grid=true", 1, "session terminal title font was not initialized", spec, polls)) return false;
    const settings = parseDockItem(readLog(log_path), 0) orelse return sfail(spec, log_path, "parse the Settings pill");
    if (!clickScanout(q, settings[0], settings[1])) return sfail(spec, log_path, "click the Settings pill");
    sleepMs(250);
    // The modes visited, as rows of the Displays list (shared/display's
    // `modes`): a wider one, kept; the smallest, left to expire when
    // Settings dies mid-preview; and the boot mode again, kept. A `+1x`
    // row boots at 1920x1080, so its wider one is 1920x1200.
    const OutMode = struct { row: usize, w: u32, h: u32, name: []const u8 };
    const wide: OutMode = if (onex) .{ .row = 6, .w = 1920, .h = 1200, .name = "1920x1200" } else .{ .row = 5, .w = 1920, .h = 1080, .name = "1920x1080" };
    const small: OutMode = .{ .row = 0, .w = 1024, .h = 768, .name = "1024x768" };
    const home: OutMode = if (onex) .{ .row = 5, .w = 1920, .h = 1080, .name = "1920x1080" } else .{ .row = 3, .w = 1280, .h = 1024, .name = "1280x1024" };
    var tb: [48]u8 = undefined;
    const wide_line = try std.fmt.allocPrint(gpa, "gpu: output {s}", .{wide.name});
    var width: u32 = screenW();
    var height: u32 = screenH();
    var ready = countOccurrences(readLog(log_path), "gui: ready");
    // Displays is a tab of the Settings window; the tab strip logs each
    // tab's centre as it paints.
    const displays = tabCenter(readLog(log_path), "tabs", 1) orelse return sfail(spec, log_path, "Displays tab missing");
    // Wait for the page to paint its list (a fresh geometry line), not a
    // fixed delay: under a loaded host the old line would be read back.
    var lists = countOccurrences(readLog(log_path), "gui: list resolution");
    if (!clickOutput(q, displays, width, height)) return false;
    if (!try waitLogN(log_path, "gui: list resolution", lists + 1, "Displays page did not open", spec, polls)) return false;
    for ([_]OutMode{ wide, small, home }, 0..) |mode, pass| {
        const row = mode.row;
        const geom = waitListGeom(spec, log_path, polls, "resolution") orelse return false;
        if (!clickOutput(q, .{ geom[0], geom[1] + geom[2] / 2 }, width, height)) return false;
        sleepMs(100);
        for (0..row) |_| {
            if (!q.sendKey("down")) return false;
            sleepMs(90);
        }
        sleepMs(150);
        ready = countOccurrences(readLog(log_path), "gui: ready");
        const target = std.fmt.bufPrint(&tb, "gpu: output {s}", .{mode.name}) catch return false;
        const changes = countOccurrences(readLog(log_path), target);
        const reflows_before = countOccurrences(readLog(log_path), "term: reflow");
        const pills_before = countOccurrences(readLog(log_path), "dock: item 3 cx=");
        if (!q.sendKey("tab")) return false;
        sleepMs(100);
        if (!q.sendKey("ret")) return false;
        if (!try waitLogN(log_path, target, changes + 1, "resolution preview failed", spec, polls)) return false;
        width = mode.w;
        height = mode.h;
        if (!try waitLogN(log_path, "gui: ready", ready + 1, "confirmation did not open", spec, polls)) return false;
        if (!try waitLogN(log_path, "term: reflow", reflows_before + 1, "existing terminal did not follow output resize", spec, polls)) return false;
        // The dock lays its pills out again at the new output, and the
        // pills below are clicked where it says they are now: wait for
        // it to say so (pills 0 to 3 are logged by then).
        _ = try waitDockItem(spec, log_path, polls, 3, pills_before + 1, "the dock did not lay its pills out again at the new output") orelse return false;
        sleepMs(500);
        _ = q.screendump(if (pass == 0) check_dir ++ "/display-1920.ppm" else if (pass == 1) check_dir ++ "/display-1024.ppm" else check_dir ++ "/display-restored.ppm");
        if (pass == 0) {
            // Maximize the live terminal at the wider output: its title bar
            // must span the whole window. The frame's clip used to stay at
            // the boot-time 1280 wide for clients that never reset it, so a
            // maximized terminal at 1920 wore a 1280-wide title bar.
            const term_pill = parseDockItem(readLog(log_path), 3) orelse return false;
            if (!clickOutput(q, term_pill, width, height)) return false; // in front
            sleepMs(250);
            const dots = termDots(readLog(log_path)) orelse return sfail(spec, log_path, "terminal dots after resize");
            var reflows = countOccurrences(readLog(log_path), "term: reflow");
            if (!clickOutput(q, .{ dots[4], dots[5] }, width, height)) return false;
            if (!try waitLogN(log_path, "term: reflow", reflows + 1, "maximize did not reflow the terminal", spec, polls)) return false;
            sleepMs(300);
            const grid_at = std.mem.lastIndexOf(u8, readLog(log_path), "term: grid ") orelse return false;
            const oy = parseAfter(readLog(log_path)[grid_at..], "oy=") orelse return false;
            // The emulator's display surface follows the guest's new mode a
            // moment after the guest has finished with it, and a dump
            // taken in between is still the old size: photograph until
            // the picture is the width the guest set (a single dump after
            // a fixed pause failed about one x86_64 gate in six).
            var img: Ppm = undefined;
            var shots: u32 = 0;
            while (true) : (shots += 1) {
                _ = q.screendump(check_dir ++ "/display-1920-term-max.ppm");
                img = readPpm(check_dir ++ "/display-1920-term-max.ppm") orelse return sfail(spec, log_path, "read maximized terminal screenshot");
                if (img.w == wide.w) break;
                if (shots == 25) return sfail(spec, log_path, "maximized screenshot width");
                sleepMs(200);
                polls.* += 2;
            }
            const bar_y = oy -| 6; // inside the title band
            const near = pixelAt(img, 600, bar_y);
            const far = pixelAt(img, 1700, bar_y); // past the old 1280
            if (!eqRgb(far, near[0], near[1], near[2])) {
                reportFailure(spec.name, "maximized terminal title bar stops short of the window edge", log_path);
                return false;
            }
            reflows = countOccurrences(readLog(log_path), "term: reflow");
            const restore_dots = termDots(readLog(log_path)) orelse return sfail(spec, log_path, "the terminal's dots after the resize");
            if (!clickOutput(q, .{ restore_dots[4], restore_dots[5] }, width, height)) return false;
            if (!try waitLogN(log_path, "term: reflow", reflows + 1, "un-maximize did not reflow the terminal", spec, polls)) return false;
            sleepMs(200);
            // Settings back in front for the next mode, as before this detour.
            const settings_pill = parseDockItem(readLog(log_path), 0) orelse return sfail(spec, log_path, "parse the Settings pill after the resize");
            if (!clickOutput(q, settings_pill, width, height)) return false;
            sleepMs(250);
        }
        if (pass == 1) {
            const rollbacks = countOccurrences(readLog(log_path), wide_line);
            const term = parseDockItem(readLog(log_path), 3) orelse return sfail(spec, log_path, "parse the Terminal pill after the resize");
            if (!clickOutput(q, term, width, height)) return false;
            sleepMs(150);
            const exits = countOccurrences(readLog(log_path), "dock: running settings=false");
            if (!q.typeText("stop settings") or !q.sendKey("ret")) return false;
            if (!try waitLogN(log_path, "dock: running settings=false", exits + 1, "Settings did not stop during preview", spec, polls)) return false;
            if (!try waitLogN(log_path, wide_line, rollbacks + 1, "preview did not revert after Settings died", spec, polls)) return false;
            width = wide.w;
            height = wide.h;
            sleepMs(500);
            const confirmations = countOccurrences(readLog(log_path), "display: mode confirmed");
            if (!q.typeText("stop dock\nstart dock\n")) return false;
            if (!try waitLogN(log_path, "display: mode confirmed", confirmations + 1, "dock did not restore the saved resolution", spec, polls)) return false;
            sleepMs(200);
            // The terminal kept the focus through the dock's restart; its
            // pill would now hide it (a pill toggles the window in front).
            ready = countOccurrences(readLog(log_path), "gui: ready");
            // Only start Settings when the home file holds the CONFIRMED
            // mode, not the abandoned 1024x768 preview.
            const monitor = monitorId(readLog(log_path)) orelse return sfail(spec, log_path, "monitor identity in the log");
            var cmd: [160]u8 = undefined;
            const check = std.fmt.bufPrint(&cmd, "if (((cat \"conf/display-{s}.msh\")? | from-data | get \"mode\") == \"{s}\") {{ start settings }}", .{ monitor, wide.name }) catch return false;
            if (!q.typeText(check) or !q.sendKey("ret")) return false;
            if (!try waitLogN(log_path, "gui: ready", ready + 1, "confirmed resolution was not persisted", spec, polls)) return false;
            sleepMs(250);
            const tab = tabCenter(readLog(log_path), "tabs", 1) orelse return sfail(spec, log_path, "Displays tab missing after the restart");
            lists = countOccurrences(readLog(log_path), "gui: list resolution");
            if (!clickOutput(q, tab, width, height)) return false;
            if (!try waitLogN(log_path, "gui: list resolution", lists + 1, "Displays page did not reopen", spec, polls)) return false;
            continue;
        }
        const action = widgetCenter(readLog(log_path), if (pass == 1) "revert" else "keep") orelse return sfail(spec, log_path, "resolution decision button missing");
        ready = countOccurrences(readLog(log_path), "gui: ready");
        if (!clickOutput(q, action, width, height)) return false;
        if (!try waitLogN(log_path, "gui: ready", ready + 1, "Displays panel did not return", spec, polls)) return false;
        sleepMs(300);
    }
    // Back to the Personal tab, where the desktop's logout exercise looks.
    const personal = tabCenter(readLog(log_path), "tabs", 0) orelse return sfail(spec, log_path, "Personal tab missing");
    if (!clickOutput(q, personal, width, height)) return false;
    sleepMs(300);
    return true;
}
/// A system-menu item's click point, by label: the bar logs each popup
/// item's row ("topbar: item y=.. h=.. <label>") after "topbar: popup at".
fn popupItem(content: []const u8, label: []const u8) ?[2]u32 {
    const pop_at = std.mem.lastIndexOf(u8, content, "topbar: popup at ") orelse return null;
    const px = parseAfter(content[pop_at..], "at ") orelse return null;
    var rest = content[pop_at..];
    while (std.mem.indexOf(u8, rest, "topbar: item y=")) |at| {
        const line_end = std.mem.indexOfScalar(u8, rest[at..], '\n') orelse rest.len - at;
        const line = rest[at .. at + line_end];
        const clean = if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
        // The label is everything after "h=N ": exact, so "Undo" cannot
        // match "Nothing to undo"'s tail.
        const h_at = std.mem.indexOf(u8, clean, "h=") orelse return null;
        const sp = std.mem.indexOfScalarPos(u8, clean, h_at, ' ') orelse return null;
        if (std.mem.eql(u8, clean[sp + 1 ..], label)) {
            const y = parseAfter(line, "y=") orelse return null;
            const h = parseAfter(line, "h=") orelse return null;
            return .{ px + 30, y + h / 2 };
        }
        rest = rest[at + line_end ..];
    }
    return null;
}

/// A bar menu title's centre from the last "topbar: menu <id> cx=X cy=Y".
fn topbarMenu(content: []const u8, id: []const u8) ?[2]u32 {
    var kb: [48]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "topbar: menu {s} cx=", .{id}) catch return null;
    const at = std.mem.lastIndexOf(u8, content, key) orelse return null;
    const line = content[at..];
    const cx = parseAfter(line, "cx=") orelse return null;
    const cy = parseAfter(line, "cy=") orelse return null;
    return .{ cx, cy };
}

/// A pressable item on the bar (`topbar: button <id> cx= cy=`).
fn topbarButton(content: []const u8, id: []const u8) ?[2]u32 {
    var kb: [48]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "topbar: button {s} cx=", .{id}) catch return null;
    const at = std.mem.lastIndexOf(u8, content, key) orelse return null;
    const line = content[at..];
    const cx = parseAfter(line, "cx=") orelse return null;
    const cy = parseAfter(line, "cy=") orelse return null;
    return .{ cx, cy };
}

/// The monitor's identity as the compositor logged it at boot
/// ("gpu: monitor <id> ..."), the key a resolution preference is kept under.
fn monitorId(content: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, content, "gpu: monitor ") orelse return null;
    const rest = content[at + "gpu: monitor ".len ..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
    return rest[0..end];
}

/// The terminal's traffic-light dots: the last "gui: dots" line the
/// terminal's own domain (`[term]`) logged. Other windows log the same
/// line, and the log is the serial's, where every domain's lines meet:
/// until 2026-12-12 this took the dots line just before the last "term:
/// grid", which the terminal logs right after its dots, and under load
/// Settings' dots came in between (the output change re-lays out both).
/// The display drill then clicked Settings' maximize dot, which lay on
/// the terminal's text ("term: copied 0 bytes"), nothing maximized, and
/// the preview ran out its 15 s while the screenshots waited for 1920
/// ("maximized screenshot width", three x86_64 gates).
fn termDots(content: []const u8) ?[6]u32 {
    return unitDots(content, "term");
}

/// The last traffic-light dots a unit's own domain logged (`[unit] gui:
/// dots ...`, the unit's name as the log has it), as termDots.
fn unitDots(content: []const u8, unit: []const u8) ?[6]u32 {
    var kb: [48]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "[{s}] gui: dots ", .{unit}) catch return null;
    const at = std.mem.lastIndexOf(u8, content, key) orelse return null;
    const eol = std.mem.indexOfScalarPos(u8, content, at, '\n') orelse return null; // a whole line only
    const line = content[at..eol]; // parseDot reads the last dots line in what it is given
    const close = parseDot(line, "close=") orelse return null;
    const min = parseDot(line, "min=") orelse return null;
    const max = parseDot(line, "max=") orelse return null;
    return .{ close[0], close[1], min[0], min[1], max[0], max[1] };
}

fn clickOutput(q: *Qmp, point: [2]u32, width: u32, height: u32) bool {
    if (!q.sendPointer(@intCast(@as(u64, point[0]) * 32768 / width), @intCast(@as(u64, point[1]) * 32768 / height))) return false;
    return q.sendClick(true) and q.sendClick(false);
}

fn openAppMenu(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, name: []const u8, width: u32, height: u32) !bool {
    const menu = topbarMenu(readLog(log_path), name) orelse return sfail(spec, log_path, "focused application's menu title missing");
    const popups = countOccurrences(readLog(log_path), "topbar: popup at");
    if (!clickOutput(q, menu, width, height)) return false;
    if (!try waitLogN(log_path, "topbar: popup at", popups + 1, "application menu did not open", spec, polls)) return false;
    sleepMs(150);
    return true;
}

/// Menus are exercised at maximum text scale on the smallest output. The
/// editor is behind resident chrome throughout; actions must reach its owner,
/// including after a picker temporarily becomes the focused application.
fn editorMenuDrive(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp, width: u32, height: u32) !bool {
    if (!try waitLogN(log_path, "topbar: active Editor token=", 1, "editor did not publish global menus", spec, polls)) return false;
    sleepMs(200);
    _ = q.screendump(check_dir ++ "/menubar-300-1024.ppm");
    const launcher_ready = countOccurrences(readLog(log_path), launcher_ready_line);
    const launcher_dismissed = countOccurrences(readLog(log_path), "launcher: dismissed");
    if (!q.chord("meta_l", "spc")) return false;
    if (!try waitLogN(log_path, launcher_ready_line, launcher_ready + 1, "large-text launcher did not open", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/launcher-300-1024.ppm");
    if (!q.sendKey("esc")) return false;
    if (!try waitLogN(log_path, "launcher: dismissed", launcher_dismissed + 1, "large-text launcher did not dismiss", spec, polls)) return false;
    const launcher_pickers = countOccurrences(readLog(log_path), "chooser: open dialog");
    if (!q.chord("meta_l", "o")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", launcher_pickers + 1, "large-text launcher dismissal lost Editor focus", spec, polls)) return false;
    if (!q.sendKey("esc")) return false;
    sleepMs(150);
    if (!try openAppMenu(spec, log_path, polls, q, "File", width, height)) return false;
    _ = q.screendump(check_dir ++ "/menu-file-300-1024.ppm");
    // Once a menu is open, moving across headings switches it without a
    // second click. Use the current output dimensions after the live resize.
    const hover_popups = countOccurrences(readLog(log_path), "topbar: popup at");
    const edit_heading = topbarMenu(readLog(log_path), "Edit") orelse return sfail(spec, log_path, "find the Edit menu title");
    if (!q.sendPointer(@intCast(@as(u64, edit_heading[0]) * 32768 / width), @intCast(@as(u64, edit_heading[1]) * 32768 / height))) return false;
    if (!try waitLogN(log_path, "topbar: popup at", hover_popups + 1, "hovering Edit did not switch the open menu", spec, polls)) return false;
    sleepMs(150);
    _ = q.screendump(check_dir ++ "/menu-hover-300-1024.ppm");
    const file_heading = topbarMenu(readLog(log_path), "File") orelse return sfail(spec, log_path, "find the File menu title after hovering");
    if (!q.sendPointer(@intCast(@as(u64, file_heading[0]) * 32768 / width), @intCast(@as(u64, file_heading[1]) * 32768 / height))) return false;
    if (!try waitLogN(log_path, "topbar: popup at", hover_popups + 2, "hovering File did not switch back", spec, polls)) return false;
    if (!q.sendKey("esc")) return false;
    sleepMs(150);
    // Escape returns keyboard focus to the editor, rather than swallowing
    // subsequent application shortcuts in the resident top bar.
    const picker_count = countOccurrences(readLog(log_path), "chooser: open dialog");
    if (!try openAppMenu(spec, log_path, polls, q, "File", width, height)) return false;
    if (!q.sendKey("down")) return false; // New -> Open
    sleepMs(100);
    const editor_activations = countOccurrences(readLog(log_path), "topbar: active Editor token=");
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "chooser: open dialog", picker_count + 1, "global File Open did not reach the editor", spec, polls)) return false;
    _ = q.screendump(check_dir ++ "/editor-picker-300-1024.ppm");
    sleepMs(200);
    if (!q.sendKey("esc")) return false;
    if (!try waitLogN(log_path, "topbar: active Editor token=", editor_activations + 1, "editor menus did not return after picker dismissal", spec, polls)) return false;
    if (!q.typeText("Large text")) return false;
    sleepMs(200);
    _ = q.screendump(check_dir ++ "/editor-300-1024.ppm");
    if (!try openAppMenu(spec, log_path, polls, q, "Edit", width, height)) return false;
    _ = q.screendump(check_dir ++ "/menu-edit-300-1024.ppm");
    const undos = countOccurrences(readLog(log_path), "topbar: action 150 accepted=true");
    if (!q.sendKey("ret")) return false; // Undo is the first enabled item.
    if (!try waitLogN(log_path, "topbar: action 150 accepted=true", undos + 1, "global Undo was not routed", spec, polls)) return false;
    sleepMs(200);
    if (!try openAppMenu(spec, log_path, polls, q, "Edit", width, height)) return false;
    const redos = countOccurrences(readLog(log_path), "topbar: action 151 accepted=true");
    // Select Redo by its stable row, independently of whether Undo remains
    // enabled (typing can span more than one undo group on a slow guest).
    const popup = parsePopup(readLog(log_path)) orelse return sfail(spec, log_path, "parse the popup geometry for Redo");
    if (!clickOutput(q, .{ popup[0] + 30, popup[1] + 4 + popup[2] + popup[2] / 2 }, width, height)) return false;
    if (!try waitLogN(log_path, "topbar: action 151 accepted=true", redos + 1, "global Redo was not routed", spec, polls)) return false;
    sleepMs(200);
    if (!try openAppMenu(spec, log_path, polls, q, "File", width, height)) return false;
    if (!clickOutput(q, .{ width - 80, height / 2 }, width, height)) return false;
    sleepMs(200);
    if (!q.typeText(".")) return false;
    // Reopening after an outside click proves dismissal does not leave a
    // stale popup intercepting the next menu or editor input.
    if (!try openAppMenu(spec, log_path, polls, q, "File", width, height)) return false;
    if (!q.sendKey("end")) return false; // Close Tab
    sleepMs(100);
    if (!q.sendKey("ret")) return false;
    sleepMs(200);
    const cancelled = countOccurrences(readLog(log_path), "editor: close cancelled");
    if (!q.sendKey("ret")) return false; // default Cancel preserves edits
    if (!try waitLogN(log_path, "editor: close cancelled", cancelled + 1, "menu Close bypassed dirty-document confirmation", spec, polls)) return false;
    sleepMs(200);
    // Force horizontal overflow at the largest text scale. New documents
    // retain the dirty first tab, and keyboard traversal reveals an earlier
    // tab even when only a few labels fit in the viewport.
    for (0..8) |_| {
        const changes = countOccurrences(readLog(log_path), "editor: tab ");
        if (!q.chord("meta_l", "n")) return false;
        if (!try waitLogN(log_path, "editor: tab ", changes + 1, "large-text New did not append a tab", spec, polls)) return false;
    }
    sleepMs(200);
    _ = q.screendump(check_dir ++ "/editor-tabs-300-1024.ppm");
    const changes = countOccurrences(readLog(log_path), "editor: tab ");
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    if (!q.chord("ctrl", "tab")) return false;
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    if (!try waitLogN(log_path, "editor: tab ", changes + 1, "large-text previous-tab traversal failed", spec, polls)) return false;
    sleepMs(150);
    _ = q.screendump(check_dir ++ "/editor-tabs-previous-300-1024.ppm");
    // Closing the whole window must still find the dirty first document,
    // even though a clean overflow tab is currently selected.
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":true,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    if (!q.chord("meta_l", "w")) return false;
    if (!q.execute("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[{\"type\":\"key\",\"data\":{\"down\":false,\"key\":{\"type\":\"qcode\",\"data\":\"shift\"}}}]}}")) return false;
    sleepMs(200);
    if (!(q.sendKey("tab") and q.sendKey("tab") and q.sendKey("ret"))) return sfail(spec, log_path, "discard the dirty tab"); // Discard
    return true;
}

/// Reach controls at maximum text scale and minimum output size, using
/// keyboard focus reveal as well as actual virtio wheel events.
fn adaptiveSettingsDrive(spec: Spec, log_path: []const u8, polls: *u64, q: *Qmp) !bool {
    const larger = widgetCenter(readLog(log_path), "larger") orelse return sfail(spec, log_path, "find the Larger button");
    for (0..6) |_| {
        const actions = countOccurrences(readLog(log_path), "gui: action larger");
        if (!clickScanout(q, larger[0], larger[1])) return false;
        if (!try waitLogN(log_path, "gui: action larger", actions + 1, "larger action lost", spec, polls)) return false;
    }
    var ready = countOccurrences(readLog(log_path), "gui: ready");
    const apply = widgetCenter(readLog(log_path), "apply") orelse return false;
    if (!clickScanout(q, apply[0], apply[1])) return false;
    if (!try waitLogN(log_path, "gui: ready", ready + 1, "3x Settings did not open", spec, polls)) return false;
    if (!try waitLogN(log_path, "ui 48px, scale 3.00", 1, "maximum text scale not applied", spec, polls)) return false;
    sleepMs(300);
    var width: u32 = screenW();
    var height: u32 = screenH();
    for ([_]usize{ 0, 3 }, 0..) |row, pass| {
        // The tab strip is the first focus target. Home scrolls the
        // viewport back to its top after the previous wheel exercise; a
        // click on the Displays tab shows that page and focuses the strip,
        // and Tab moves on to the resolution list.
        if (!q.sendKey("home")) return false;
        sleepMs(150);
        const displays = tabCenter(readLog(log_path), "tabs", 1) orelse return sfail(spec, log_path, "large-text Displays tab missing");
        const lists = countOccurrences(readLog(log_path), "gui: widget resolution at");
        if (!clickOutput(q, displays, width, height)) return false;
        if (!try waitLogN(log_path, "gui: widget resolution at", lists + 1, "large-text Displays did not open", spec, polls)) return false;
        sleepMs(150);
        if (!q.sendKey("tab")) return false;
        // A selection event enables Preview, including for the first row.
        sleepMs(150);
        if (!q.sendKey("down")) return false;
        sleepMs(100);
        if (!q.sendKey("up")) return false;
        sleepMs(100);
        for (0..row) |_| {
            if (!q.sendKey("down")) return false;
            sleepMs(100);
        }
        if (!q.sendKey("tab")) return false;
        sleepMs(150);
        ready = countOccurrences(readLog(log_path), "gui: ready");
        if (!q.sendKey("ret")) return false;
        if (!try waitLogN(log_path, "gui: ready", ready + 1, "large-text preview failed", spec, polls)) return false;
        width = if (pass == 0) 1024 else 1280;
        height = if (pass == 0) 768 else 1024;
        sleepMs(200);
        ready = countOccurrences(readLog(log_path), "gui: ready");
        if (!q.sendKey("ret")) return false; // focused Keep resolution
        // Keeping returns to Settings, on the Displays tab; Personal is
        // the tall page the scroll exercise wants.
        if (!try waitLogN(log_path, "gui: ready", ready + 1, "large-text Settings did not return", spec, polls)) return false;
        sleepMs(300);
        const personal = tabCenter(readLog(log_path), "tabs", 0) orelse return sfail(spec, log_path, "large-text Personal tab missing");
        if (!clickOutput(q, personal, width, height)) return false;
        sleepMs(200);
        if (pass == 0) {
            _ = q.screendump(check_dir ++ "/settings-300-1024-top.ppm");
            if (!q.chord("shift", "tab")) return false; // last control, initially offscreen
            sleepMs(200);
            _ = q.screendump(check_dir ++ "/settings-300-1024-focus.ppm");
            if (!q.sendKey("home")) return false;
            sleepMs(100);
            const wheels = countOccurrences(readLog(log_path), "gui: scrolled");
            if (!q.sendPointer(16384, 16384)) return false;
            if (!q.sendButton("wheel-down", true) or !q.sendButton("wheel-down", false)) return false;
            if (!try waitLogN(log_path, "gui: scrolled", wheels + 1, "wheel did not scroll Settings", spec, polls)) return false;
            _ = q.screendump(check_dir ++ "/settings-300-1024-wheel.ppm");
            // Launch the real session editor with maximum text scaling. The
            // broker uses the session home, while the editor has no view cap.
            const editor_ready = countOccurrences(readLog(log_path), "editor: ready");
            const editor_exit = countOccurrences(readLog(log_path), "editor: exit");
            const editor_pill = parseDockItem(readLog(log_path), 4) orelse return sfail(spec, log_path, "parse the Editor pill");
            if (!clickOutput(q, editor_pill, width, height)) return sfail(spec, log_path, "click the Editor pill");
            if (!try waitLogN(log_path, "editor: ready", editor_ready + 1, "session editor did not launch", spec, polls)) return false;
            const settings_active = countOccurrences(readLog(log_path), "topbar: active Settings");
            if (!try editorMenuDrive(spec, log_path, polls, q, width, height)) return false;
            if (!try waitLogN(log_path, "editor: exit", editor_exit + 1, "session editor did not close", spec, polls)) return false;
            // Focus returns to Settings after the editor's asynchronous
            // teardown: the top bar says so (its pill would hide the window
            // now in front rather than raise it).
            if (!try waitLogN(log_path, "topbar: active Settings", settings_active + 1, "focus did not return to Settings after the editor closed", spec, polls)) return false;
            sleepMs(200);
        }
    }
    // Focus sits on the tab strip; Tab reveals Smaller. Restore the
    // original scale before the desktop's existing logout exercise.
    if (!q.sendKey("tab")) return false;
    sleepMs(100);
    for (0..6) |_| {
        const actions = countOccurrences(readLog(log_path), "gui: action smaller");
        if (!q.sendKey("ret")) return false;
        if (!try waitLogN(log_path, "gui: action smaller", actions + 1, "smaller action lost", spec, polls)) return false;
    }
    for (0..5) |_| {
        if (!q.sendKey("tab")) return false;
        sleepMs(100);
    }
    ready = countOccurrences(readLog(log_path), "gui: ready");
    if (!q.sendKey("ret")) return false;
    if (!try waitLogN(log_path, "gui: ready", ready + 1, "scale reset could not reach Apply", spec, polls)) return false;
    sleepMs(300);
    return true;
}
