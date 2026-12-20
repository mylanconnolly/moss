//! The root task: deliberately near-finished. It receives the boot grants
//! (debug log + spawn authority), starts the init service, supervises only
//! init, and otherwise stays out of the way. Init crashing must never take
//! the system's resource ledger with it — so the ledger-holder does nothing
//! else.
//!
//! Grant layout (fresh table, insert order
//! log→spawner→entropy→platform→windows): log arrives in x0; spawner at
//! slot 1; entropy at slot 2; the platform capability at slot 3; the
//! ECAM and MMIO windows at slots 4 and 5 (when the machine has a PCI
//! host). Root hands the platform capability to the devicetree
//! enumerator (dtsvc) and the windows to the PCI one (pcisvc), collects
//! the device capabilities they register, and forwards them to init
//! over init's boot channel, each filed by kind — root never uses them.

const builtin = @import("builtin");
const shared = @import("shared");
const usys = @import("usys.zig");
const loader = @import("loader.zig");
const boot = @import("boot.zig");
const parttable = @import("mosslib").parttable;

comptime {
    asm (usys.imageHeader("root"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

const spawner: u64 = @bitCast(shared.Handle{ .slot = 1, .generation = 1 });
const entropy_h: u64 = @bitCast(shared.Handle{ .slot = 2, .generation = 1 });
const platform_h: u64 = @bitCast(shared.Handle{ .slot = 3, .generation = 1 });
const ecam_h: u64 = @bitCast(shared.Handle{ .slot = 4, .generation = 1 });
const mmio_h: u64 = @bitCast(shared.Handle{ .slot = 5, .generation = 1 });
// As many as the kernel's table holds (kernel/pci.zig): the Pi 5
// registers 19.
const max_devices = 32;
var devices: [max_devices]struct { cap: u64, kind: u64 } = undefined;
var ndevices: usize = 0;
const max_init_restarts = 1;

var stage: loader.Stage = undefined;
var blob_va: u64 = 0;
var blob_len: u64 = 0;

/// The boot's arguments, read once: root holds the platform.
var args_buf: [512]u8 = undefined;
var args: []const u8 = "";

/// How much a program root starts is to say (shared.LogLevel): `quiet`
/// in the boot's arguments keeps everything to warnings, and
/// `debug=a,b` (or `debug=all`) has the ones it names say everything.
fn levelFor(name: []const u8) shared.LogLevel {
    const std = @import("std");
    var words = std.mem.tokenizeAny(u8, args, " \t\r\n");
    while (words.next()) |word| {
        if (!std.mem.startsWith(u8, word, "debug=")) continue;
        var names = std.mem.tokenizeScalar(u8, word[6..], ',');
        while (names.next()) |n| {
            if (std.mem.eql(u8, n, "all") or std.mem.eql(u8, n, name)) return .debug;
        }
    }
    return if (parttable.hasWord(args, "quiet")) .warn else .info;
}

export fn umain(log_h: u64, _: u64, arg: u64, bva: u64, blen: u64) callconv(.c) noreturn {
    args = usys.bootArgs(platform_h, &args_buf);
    usys.log_level = levelFor("root");
    _ = usys.log(log_h, "root: up; starting init");
    blob_va = bva;
    blob_len = blen;
    stage = loader.Stage.init(loader.Stage.default_pages) orelse usys.exit(104);

    const notif = usys.notifyCreate();
    if (notif.err != .ok) usys.exit(100);
    if (usys.watchDeaths(notif.data[0]) != .ok) usys.exit(101);

    enumerate(log_h);
    var restarts: u64 = 0;
    var init_ctl = spawnInit(log_h, arg);
    while (true) {
        _ = usys.notifyWait(notif.data[0]);
        const st = usys.domainStat(init_ctl);
        if (st.err != .ok) usys.exit(102);
        if (st.data[0] != @intFromEnum(shared.DomainState.dead)) continue;

        if (st.data[1] == 0) {
            _ = usys.log(log_h, "root: init exited cleanly; done");
            usys.exit(0);
        }
        // A power request ended init on purpose: pass the code up to the
        // kernel (off or reset) rather than restart a system that asked to
        // stop — the first time this ran, root revived init and the
        // machine booted straight back to the greeter.
        if (st.data[1] == shared.exit_power_off or st.data[1] == shared.exit_power_restart) {
            _ = usys.log(log_h, if (st.data[1] == shared.exit_power_restart) "root: init ended for a restart" else "root: init ended for a shutdown");
            usys.exit(st.data[1]);
        }
        if (restarts == max_init_restarts) {
            _ = usys.warn(log_h, "root: init keeps dying; giving up");
            usys.exit(st.data[1]);
        }
        restarts += 1;
        _ = usys.warn(log_h, "root: init died; restarting it");
        _ = usys.capDrop(init_ctl);
        init_ctl = spawnInit(log_h, arg);
    }
}

fn spawnInit(log_h: u64, arg: u64) u64 {
    if (!stage.load(blob_va, blob_len, .init)) {
        _ = usys.warn(log_h, "root: init image missing from the boot archive");
        usys.exit(105);
    }
    const ch = usys.chanCreate();
    if (ch.err != .ok) usys.exit(106);
    const r = usys.spawn(
        spawner,
        stage.handle,
        arg,
        ch.data[0],
        shared.SpawnFlags.grant_log | shared.SpawnFlags.grant_spawner | shared.SpawnFlags.grant_bootfs | shared.SpawnFlags.chan_side_a | shared.SpawnFlags.grant_hypervisor,
        // init's slice: 12MB kobj, 392MB user (its units nest inside). 64MB
        // ran out on 2026-09-17 once every GUI boot also ran the network
        // service; 96MB cannot hold a guest node (a VMM with 128MB of
        // guest RAM) beside the desktop; 320MB could not hold a session
        // whose browser keeps two 108MB pages (2026-09-28). The hypervisor flag is honoured
        // only when root holds the cap (the kernel checks), so a boot
        // without one simply has no VMM to start. 392MB was 9MB short on
        // 2026-12-17: the browser drill's desktop (two pages, the save
        // dialog, five fixture servers) left the slow server no room for
        // a third 12MB worker once the page domain had grown by 3MB, and
        // a download's connection was refused. 448MB: these are limits,
        // not reservations of the machine's memory. 1020MB since the
        // page grew from 118 to 404MB (2026-12-18: the session 360 to
        // 932; DESIGN, "A page's memory map"). 1044MB since the browser
        // keeps its sites' storage and cookies in a 24MB heap of its own
        // (2026-12-19: the Web app 828 to 852, the session 932 to 956).
        // 1140MB since a page's script cells grew from 48 to 96MB, the
        // page 404 to 452MB (2026-12-19: the Web app 852 to 948, a
        // person 900 to 996, the session 956 to 1052).
        usys.kbLimits(12 << 10, 1140 << 10),
    );
    _ = usys.capDrop(ch.data[0]);
    if (r.err != .ok) {
        _ = usys.warn(log_h, "root: failed to spawn init");
        usys.exit(103);
    }
    // The devices go to init, which hands them to drivers per unit file.
    const b = ch.data[1];
    var ok = boot.giveCap(b, .entropy, entropy_h);
    for (devices[0..ndevices]) |dev| {
        if (!ok) break;
        ok = boot.giveDevice(b, dev.cap, dev.kind);
    }
    // Which partition the system is on, if the boot's arguments say:
    // root reads them (it holds the platform) and passes that one fact.
    if (parttable.rootArg(args)) |id| {
        const std = @import("std");
        ok = ok and boot.give(b, .{
            .root_part = .{
                .lo = std.mem.readInt(u64, id[0..8], .little),
                .hi = std.mem.readInt(u64, id[8..16], .little),
                // Bit 1: these arguments are for this boot only (`once`,
                // lib/bootflags.zig); who puts the standing ones back is
                // init's to start.
                .flags = @intFromBool(parttable.hasWord(args, "unattended")) | (@as(u64, @intFromBool(parttable.hasWord(args, "once"))) << 1),
            },
        }, 0);
    }
    // How much the system says: `quiet` (warnings only) and
    // `debug=a,b` (those units also say what they measure). Root passes
    // the words on; what they mean for each unit is init's.
    if (parttable.hasWord(args, "quiet")) ok = ok and boot.give(b, .{ .log_level = .{ .level = @intFromEnum(shared.LogLevel.warn) } }, 0);
    {
        const std = @import("std");
        var words = std.mem.tokenizeAny(u8, args, " \t\r\n");
        while (words.next()) |word| {
            // `try=NAME`: a trial for this boot (lib/bootflags). Passed on
            // whatever else the line says; init decides whether it runs
            // (only at a boot that says `once`).
            if (std.mem.startsWith(u8, word, "try=")) {
                const name = word[4..];
                if (name.len == 0 or name.len > 24) continue;
                const w = shared.strToWords(name);
                ok = ok and boot.give(b, .{ .try_unit = .{ .a = w[0], .b = w[1], .c = w[2] } }, 0);
                continue;
            }
            // `display=NAME`: which display this boot uses (lib/bootflags).
            // Passed on as a name; which unit that starts is init's.
            if (std.mem.startsWith(u8, word, "display=")) {
                const name = word["display=".len..];
                if (name.len == 0 or name.len > 24) continue;
                const w = shared.strToWords(name);
                ok = ok and boot.give(b, .{ .display_choice = .{ .a = w[0], .b = w[1], .c = w[2] } }, 0);
                continue;
            }
            if (!std.mem.startsWith(u8, word, "debug=")) continue;
            var names = std.mem.tokenizeScalar(u8, word[6..], ',');
            while (names.next()) |name| {
                if (name.len > 24) continue;
                const w = shared.strToWords(name);
                ok = ok and boot.give(b, .{ .debug_unit = .{ .a = w[0], .b = w[1], .c = w[2] } }, 0);
            }
        }
    }
    ok = ok and boot.give(b, .go, 0);
    if (!ok) {
        _ = usys.warn(log_h, "root: init did not take its boot setup");
        usys.exit(107);
    }
    _ = usys.capDrop(b);
    return r.data[0];
}

/// Firmware's job, in programs: spawn each enumerator with what it may
/// enumerate and collect the device capabilities it registers. Root
/// holds the authority (the platform capability, the PCI windows) and
/// uses none of it.
fn enumerate(log_h: u64) void {
    // What the machine's devicetree describes outside any bus (a UART,
    // an SoC's generator): dtsvc's. A machine described another way
    // (x86_64: ACPI) has no tree, and no such enumerator yet.
    if (builtin.cpu.arch == .aarch64) {
        if (startEnumerator(log_h, .dtsvc, "dtsvc")) |e| {
            if (boot.giveCap(e.chan, .platform, platform_h) and boot.give(e.chan, .go, 0)) collect(log_h, e.chan);
            _ = usys.capDrop(e.chan);
            _ = usys.capDrop(e.ctl);
        }
    }
    // The PCI bus: pcisvc's. A machine without a PCI host has no windows.
    if (usys.windowMap(ecam_h, 0, 0).err != .ok) return;
    const e = startEnumerator(log_h, .pcisvc, "pcisvc") orelse usys.exit(108);
    if (!(boot.giveCap(e.chan, .ecam, ecam_h) and boot.giveCap(e.chan, .mmio, mmio_h) and boot.give(e.chan, .go, 0))) usys.exit(111);
    collect(log_h, e.chan);
    _ = usys.capDrop(e.chan);
    _ = usys.capDrop(e.ctl);
}

const Enumerator = struct { chan: u64, ctl: u64 };

/// Spawn an enumerator with a log and its boot channel; what it may
/// enumerate arrives over that channel.
fn startEnumerator(log_h: u64, image: shared.ImageId, comptime name: []const u8) ?Enumerator {
    if (!stage.load(blob_va, blob_len, image)) {
        _ = usys.warn(log_h, "root: " ++ name ++ " image missing from the boot archive");
        return null;
    }
    const ch = usys.chanCreate();
    if (ch.err != .ok) usys.exit(109);
    const r = usys.spawn(spawner, stage.handle, 0, ch.data[0], shared.SpawnFlags.grant_log | shared.SpawnFlags.chan_side_a, usys.kbLimits(1 << 10, 2 << 10));
    _ = usys.capDrop(ch.data[0]);
    if (r.err != .ok) usys.exit(110);
    const level = levelFor(name);
    if (level != .info and !boot.give(ch.data[1], .{ .log_level = .{ .level = @intFromEnum(level) } }, 0)) usys.exit(110);
    return .{ .chan = ch.data[1], .ctl = r.data[0] };
}

/// Take every device an enumerator registered: its capability and kind.
fn collect(log_h: u64, b: u64) void {
    while (true) {
        if (ndevices == max_devices) {
            // Ask once more: a device left behind is said, not dropped.
            switch (usys.callTypedCap(shared.PciReq, shared.PciResp, b, .next, 0)) {
                .ok => |ok| if (ok.rep == .device) {
                    _ = usys.warn(log_h, "root: more devices than root can hold; the rest are not handed to anything");
                },
                .err => {},
            }
            break;
        }
        switch (usys.callTypedCap(shared.PciReq, shared.PciResp, b, .next, 0)) {
            .ok => |ok| switch (ok.rep) {
                .device => |dv| {
                    if (ok.cap == 0) break;
                    devices[ndevices] = .{ .cap = ok.cap, .kind = dv.kind };
                    ndevices += 1;
                },
                .done => break,
            },
            .err => break,
        }
    }
}
