//! mshrun — a script as a program. Runs the mshl script named by its
//! argument, read through the one view it was handed, with the shared
//! file commands as its host and nothing else: a script has exactly the
//! authority its manifest or unit file gives it. Under msh (`run mshrun
//! PATH`) it has the console and hands its last value back through
//! `out`; as a unit it logs what it renders and exits — 0, or 1 with
//! the error on the log. Spawned by the fabric (arg 1) it is a REMOTE
//! STAGE: it serves RunReq on the channel it was born with — a script
//! and its input arrive in an attached buffer, the value goes back the
//! same way — answers once, and exits.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const fsc = @import("fsclient.zig");
const fscmds = @import("fscmds.zig");
const netcmds = @import("netcmds.zig");
const localecmds = @import("localecmds.zig");
const keyboardcmds = @import("keyboardcmds.zig");
const noticecmds = @import("noticecmds.zig");
const sitecmds = @import("sitecmds.zig");
const confcmds = @import("confcmds.zig");
const httpcmds = @import("httpcmds.zig");
const webcmds = @import("webcmds.zig");
const webrender = @import("webrender.zig");
const jscmds = @import("jscmds.zig");
const pickcmds = @import("pickcmds.zig");
const helpcmds = @import("helpcmds.zig");
const tlscmds = @import("tlscmds.zig");
const fabcmds = @import("fabcmds.zig");
const workcmds = @import("workcmds.zig");
const guicmds = @import("guicmds.zig");
const sesscmds = @import("sesscmds.zig");
const acctcmds = @import("acctcmds.zig");
const calccmds = @import("calccmds.zig");
const urlcmds = @import("urlcmds.zig");
const loader = @import("loader.zig");
const progload = @import("progload.zig");
const syscmds = @import("syscmds.zig");
const tty = @import("tty.zig");
const boot = @import("boot.zig");
const result = @import("result.zig");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const Value = mshl.Value;

/// The stack this image asks for, and what of it is kept back below
/// the deepest msh call: a command run at the bottom of a recursion
/// (a `fetch` over TLS wants more than 120 KB) must still have room,
/// and so must what was already in use when the interpreter began.
const stack_pages = 128;
const stack_reserve = 176 << 10;
/// How much more stack calls may take once they have nested past this
/// one, a piece at a time and given back as they return (see
/// `usys.deep_stack`): some thousands of levels, and the end of a
/// function that calls itself without stopping. It is set a little
/// under what a line's memory lets calls nest anyway (each one that
/// waits holds its names there), so that a recursion without end is
/// told it is one.
const stack_room = 4 << 20;

/// The name the image carries: `mshrun`, or what a program built from
/// this one with something more calls itself (`user/pictures.zig`).
const image_name = if (@hasDecl(@import("root"), "runner_image_name")) @import("root").runner_image_name else "mshrun";

comptime {
    asm (usys.imageHeaderStack(image_name, stack_pages));
}

pub const panic = std.debug.FullPanic(uPanic);

/// A panic says what it was on the log before the exit: a silent 255
/// from an essential unit reads as a hang from the console.
/// The panic line carries the faulting address and a walk up the frame
/// chain (each aarch64 frame is [fp, lr]); symbolize them against the
/// build's `mshrun.elf` with `nm -n` / `objdump -d -l` (HACKING.md).
fn uPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    var buf: [240]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&buf, "panic: {s} (at 0x{x})", .{ msg, ret_addr orelse 0 }) catch "panic");
    var fp: usize = @frameAddress();
    var depth: usize = 0;
    while (fp != 0 and depth < 12) : (depth += 1) {
        const frame: *const [2]usize = @ptrFromInt(fp);
        _ = usys.warn(glog, std.fmt.bufPrint(&buf, "  frame {d}: 0x{x}", .{ depth, frame[1] }) catch "?");
        if (frame[0] <= fp) break;
        fp = frame[0];
    }
    usys.exit(255);
}

var glog: u64 = 0;
var view_chan: u64 = 0;
var view_buf: [*]u8 = undefined;
var assets_chan: u64 = 0;
var assets_buf: [*]u8 = undefined;
/// When this script was granted a spawner, the stage its `spawn`
/// workers are loaded into, and the spawner slot (slot 2, insert order
/// log->chan->spawner). 0 = not granted: `spawn` is refused.
var run_stage: loader.Stage = undefined;
var worker_spawner: u64 = 0;
/// The worker/service commands are wired (a spawner or a fabric).
var workcmds_on = false;
var has_console = false;

// The interpreter's memory: an arena for the whole run (a script is one
// evaluation, statement by statement) and a pool for what it binds.
// The arena a top-level statement evaluates in — a whole `gui { … }`
// program with its AST lives here for as long as its window is open;
// 1 MiB held a 10 KB settings script and not a 19 KB one (2026-09-17);
// nor, on 2026-12-17, the 36 KB one with its Keyboard tab (out of
// memory three events into a window that had opened). A script of the
// archive larger than `big_script` may grow its arena to `big_line`
// and its boxes to `big_chunks`; every other script to `small_line`
// and `small_chunks`.
//
// Both are reserved (`usys.reserved`; DESIGN, "Committed memory"):
// committed as they grow, so a script is charged for what it has used
// and the image for none of it. (Until 2026-12-21 they were 2 MB of
// .bss every msh program was charged at spawn and touched 160 KB of,
// and a large script's arena and boxes were shared buffers mapped for
// it, charged to the machine's shared account.) A refused commit is the
// interpreter's out of memory.
const big_script = 32 << 10;
const small_line = 1 << 20;
const big_line = 2 << 20;
var line_mem: [big_line]u8 align(4096) linksection(usys.reserved) = undefined;
var line_bits: [mosslib.commit.Region.bitsFor(big_line)]u64 = undefined;
var line_reg: ?mosslib.commit.Region = null;
var line_fba: mosslib.commit.Bump = undefined;
var line_limit: usize = small_line;
/// A fresh line arena (what it held before is given up; its pages stay
/// committed for the next).
fn lineArena() mosslib.commit.Bump {
    if (line_reg == null) {
        line_reg = usys.reservedRegion(&line_mem, &line_bits);
        line_reg.?.step = 64 << 10;
    }
    return mosslib.commit.Bump.init(&line_reg.?, line_limit);
}
// 4096 chunks (1 MB): the browser's retained set — its spec, its state,
// two turn snapshots (the tree is copied at every checkpoint, the old
// one released after) — sat at 1668 chunks before its first action and
// filled 2048 on the second tab (2026-09-18). A large script's boxes
// (as its statements get `big_line`): 16384 chunks (4 MB). The browser's
// own code outgrew 4096 on 2026-12-17 (its address bar, search and
// Settings: 3634 of 4096 chunks full before its window had drawn).
const small_chunks = 4096;
const big_chunks = 16384;
const BoxPool = mosslib.pool.Grown(256, big_chunks);
var box_mem: [BoxPool.bytes]u8 align(4096) linksection(usys.reserved) = undefined;
var box_bits: [mosslib.commit.Region.bitsFor(BoxPool.bytes)]u64 = undefined;
var box_reg: mosslib.commit.Region = undefined;
var box_pool: BoxPool = .{};
fn boxes() std.mem.Allocator {
    if (box_pool.cap == 0) box_pool.cap = small_chunks;
    if (box_pool.region == null) {
        box_reg = usys.reservedRegion(&box_mem, &box_bits);
        box_reg.step = 64 << 10;
        box_pool.region = &box_reg;
    }
    return box_pool.allocator();
}
fn poolUsed() []const bool {
    return box_pool.used[0..if (box_pool.cap == 0) small_chunks else box_pool.cap];
}
fn poolBusy() usize {
    var busy: usize = 0;
    for (poolUsed()) |u| if (u) {
        busy += 1;
    };
    return busy;
}
var host_ctx: u8 = 0;
var fs_ctx = fscmds.Fs{ .edit = @import("documentlaunch.zig").open, .show = @import("documentlaunch.zig").view, .resolve = resolve, .root = 0, .derive = viewDerive, .leave = viewLeave, .depth = viewDepth };
/// The stores `use NAME` reads a module from: `img/` in the view when
/// there is one, and the system store when the manifest gives it.
var stores: [2]?fscmds.Store = .{ null, null };
var net: ?netcmds.Net = null;
var fab: ?fabcmds.Fab = null;
/// The boot archive, when the manifest grants `bootfs`: scripts may be
/// read from it (a unit's `script:` path) even with no view at all.
var blob: []const u8 = "";

fn resolve(it: *mshl.Interp, path: []const u8) mshl.Error!fscmds.Target {
    if (view_chan == 0) return it.fail("no filesystem view was given to this script", .{});
    return .{ .chan = view_chan, .buf = view_buf, .path = path };
}

// Capability-scoped views: a stack of derived sub-views over the base view.
// `view_chan`/`view_buf` always point at the active (top) one; each frame
// remembers the parent to restore and the derived cap/buffer to revoke and
// free on the way out. This is how `fs-derive`/`fs-leave` narrow the file
// explorer to a read-only subtree and back.
const ViewFrame = struct { chan: u64, buf_va: u64, buf_cap: u64, badge: u64, parent_chan: u64, parent_buf: [*]u8 };
var view_stack: [6]ViewFrame = undefined;
var view_depth: usize = 0;

fn viewDerive(it: *mshl.Interp, path: []const u8, ro: bool) mshl.Error!bool {
    if (view_chan == 0) return it.fail("fs-derive: no filesystem view", .{});
    if (view_depth >= view_stack.len) return it.fail("fs-derive: views nested too deep", .{});
    const d = fsc.fsDeriveBadged(view_chan, view_buf, path, ro) orelse return false;
    const ab = fsc.attachBuf(d.cap);
    if (ab.va == 0) {
        _ = usys.capDrop(d.cap);
        return false;
    }
    view_stack[view_depth] = .{ .chan = d.cap, .buf_va = ab.va, .buf_cap = ab.cap, .badge = d.badge, .parent_chan = view_chan, .parent_buf = view_buf };
    view_depth += 1;
    view_chan = d.cap;
    view_buf = @ptrFromInt(ab.va);
    fs_ctx.root = view_chan;
    return true;
}

fn viewLeave(_: *mshl.Interp) mshl.Error!bool {
    if (view_depth == 0) return false;
    view_depth -= 1;
    const f = view_stack[view_depth];
    _ = fsc.fsRevoke(f.parent_chan, f.badge); // withdraw the view we minted
    _ = usys.shmUnmap(f.buf_va);
    _ = usys.capDrop(f.buf_cap);
    _ = usys.capDrop(f.chan);
    view_chan = f.parent_chan;
    view_buf = f.parent_buf;
    fs_ctx.root = view_chan;
    return true;
}

fn viewDepth() usize {
    return view_depth;
}

fn hostSignature(_: *anyopaque, name: []const u8) ?mshl.Signature {
    if (fscmds.signature(name)) |sig| return sig;
    if (workcmds_on) {
        if (workcmds.signature(name)) |sig| return sig;
    }
    if (net != null) {
        if (tlscmds.signature(name)) |sig| return sig;
        if (netcmds.signature(name)) |sig| return sig;
        if (httpcmds.signature(name)) |sig| return sig;
    }
    if (fab != null) {
        if (fabcmds.signature(name)) |sig| return sig;
    }
    if (guicmds.on()) {
        if (guicmds.signature(name)) |sig| return sig;
    }
    if (sesscmds.on()) {
        if (acctcmds.signature(name)) |sig| return sig;
        if (sesscmds.signature(name)) |sig| return sig;
    }
    if (confcmds.on()) {
        if (confcmds.signature(name)) |sig| return sig;
    }
    if (localecmds.on()) {
        if (localecmds.signature(name)) |sig| return sig;
    }
    if (keyboardcmds.on()) {
        if (keyboardcmds.signature(name)) |sig| return sig;
    }
    if (webcmds.signature(name)) |sig| return sig;
    if (webrender.signature(name)) |sig| return sig;
    if (jscmds.signature(name)) |sig| return sig;
    if (pickcmds.signature(name)) |sig| return sig;
    if (helpcmds.signature(name)) |sig| return sig;
    if (calccmds.signature(name)) |sig| return sig;
    if (urlcmds.signature(name)) |sig| return sig;
    if (noticecmds.signature(name)) |sig| return sig;
    if (sitecmds.signature(name)) |sig| return sig;
    return syscmds.signature(name);
}

fn hostCall(_: *anyopaque, it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!?Value {
    if (try fscmds.call(&fs_ctx, it, name, args, input)) |v| return v;
    if (workcmds_on) {
        if (try workcmds.call(it, name, args, input)) |v| return v;
    }
    if (net) |*nt| {
        // tls first: it answers for the socket commands on its own handles.
        if (try tlscmds.call(nt, it, name, args, input)) |v| return v;
        if (try netcmds.call(nt, it, name, args, input)) |v| return v;
        if (try httpcmds.call(nt, it, name, args, input)) |v| return v;
    }
    if (fab) |*fb| {
        if (try fabcmds.call(fb, it, name, args, input)) |v| return v;
    }
    if (guicmds.on()) {
        if (try guicmds.call(it, name, args, input)) |v| return v;
    }
    if (sesscmds.on()) {
        if (try acctcmds.call(it, name, args)) |v| return v;
        if (try sesscmds.call(it, name, args)) |v| return v;
    }
    if (confcmds.on()) {
        if (try confcmds.call(it, name, args, input)) |v| return v;
    }
    if (localecmds.on()) {
        if (try localecmds.call(it, name, args, input)) |v| return v;
    }
    if (keyboardcmds.on()) {
        if (try keyboardcmds.call(it, name, args, input)) |v| return v;
    }
    if (try webcmds.call(it, name, args, input)) |v| return v;
    if (try webrender.call(it, name, args, input)) |v| return v;
    if (try jscmds.call(it, name, args, input)) |v| return v;
    if (try pickcmds.call(it, name, args, input)) |v| return v;
    if (try helpcmds.call(it, name, args, input)) |v| return v;
    if (try calccmds.call(it, name, args, input)) |v| return v;
    if (try urlcmds.call(it, name, args, input)) |v| return v;
    if (try noticecmds.call(it, name, args, input)) |v| return v;
    if (try sitecmds.call(it, name, args, input)) |v| return v;
    if (try syscmds.call(it, name, args)) |v| return v;
    return null;
}

/// Rendered text goes to the console when there is one, else to the
/// log a line at a time.
fn emit(text: []const u8) void {
    if (has_console) return tty.text(text);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var buf: [256]u8 = undefined;
        const pre = "mshrun: ";
        @memcpy(buf[0..pre.len], pre);
        const n = @min(line.len, buf.len - pre.len);
        @memcpy(buf[pre.len .. pre.len + n], line[0..n]);
        _ = usys.log(glog, buf[0 .. pre.len + n]);
    }
}

fn fail(what: []const u8, msg: []const u8) noreturn {
    var buf: [320]u8 = undefined;
    var n: usize = 0;
    for ([_][]const u8{ "mshrun: ", what, ": ", msg }) |part| {
        const k = @min(part.len, buf.len - n);
        @memcpy(buf[n .. n + k], part[0..k]);
        n += k;
    }
    if (has_console) {
        tty.out(buf[0..n]);
        tty.out("\r\n");
    } else _ = usys.warn(glog, buf[0..n]);
    usys.exit(1);
}

/// Load the mshrun image into the run stage for a `spawn` worker (the
/// worker is mshrun in its serving mode) — from this script's own
/// stores, verified. null on any failure; workcmds turns that into the
/// `spawn` result's err.
fn loadWorkerStage(it: *mshl.Interp) ?u64 {
    return progload.loadImage(it, "mshrun", &stores, &run_stage);
}

/// `build-info`: the build record, from the boot archive this program
/// was granted.
fn buildText() ?[]const u8 {
    if (blob.len == 0) return null;
    return shared.marcFind(blob, "conf/build.msh");
}

fn helpLocal(url: []const u8) ?@import("webhost.zig").Local {
    const s = helpcmds.serve(url) orelse return null;
    return .{ .bytes = s.bytes, .ct = s.ct, .status = s.status };
}

export fn umain(log_h: u64, chan_h: u64, arg: u64, blob_va: u64, blob_len: u64) callconv(.c) noreturn {
    glog = log_h;
    if (blob_va != 0) blob = @as([*]const u8, @ptrFromInt(blob_va))[0..blob_len];
    if (arg == 1) serveRemote(chan_h);
    if (arg == 2) serveWorker(chan_h, null);
    const setup = boot.take(chan_h);
    has_console = setup.has(.console) and setup.has(.console_buf);
    if (has_console) tty.attach(&setup);
    if (setup.has(.view)) {
        view_chan = setup.cap(.view);
        view_buf = @ptrFromInt(fsc.attachBuf(view_chan).va);
        fs_ctx.root = view_chan;
        if (fsc.fsDerive(view_chan, view_buf, "img", true)) |own| {
            stores[0] = .{ .chan = own, .buf = @ptrFromInt(fsc.attachBuf(own).va), .name = "your store" };
        }
    }
    if (setup.has(.store)) {
        const st = setup.cap(.store);
        stores[1] = .{ .chan = st, .buf = @ptrFromInt(fsc.attachBuf(st).va), .name = "the system store" };
    }
    fs_ctx.stores = &stores;
    const fab_chan: u64 = if (setup.has(.fabric)) setup.cap(.fabric) else 0;
    // A spawner lands at slot 2 (grant insert order log->chan->spawner);
    // we cannot read our own grants, so probe it — a spawn-gated read
    // that answers only for a real spawner. With one, a script may
    // offload work: `spawn { handler }` and `x | call $w`, workers being
    // mshrun in its serving mode, staged from our own stores.
    {
        // Slot 2 is the first granted authority beyond the log: a spawner
        // when the unit has one, else an introspect cap when it has that.
        // `cap_kind` tells which; a ledger-reader is not a spawner (the
        // old `sysinfo` probe took it for one and staged workers it could
        // never spawn).
        const slot2: u64 = @bitCast(shared.Handle{ .slot = 2, .generation = 1 });
        switch (usys.capKind(slot2) orelse .none) {
            .spawner => {
                run_stage = loader.Stage.init(loader.Stage.default_pages) orelse usys.exit(148);
                worker_spawner = slot2;
                workcmds.introspect = slot2; // a spawner reads the ledger too
            },
            .introspect => workcmds.introspect = slot2,
            else => {},
        }
    }
    // The worker commands are always wired; each self-guards on the cap it
    // needs, so `spawn` without a spawner, `dial` without a fabric, etc.
    // fail with a clear message rather than reading as an unknown command.
    // This also lets a fabric-free GUI (the local file explorer) name the
    // network commands: `net-rows` returns an empty peer list without a
    // fabric, so the same explorer script runs local-only or networked.
    const init_cap: u64 = if (setup.has(.init)) setup.cap(.init) else 0;
    workcmds_on = true;
    workcmds.setup(worker_spawner, loadWorkerStage, view_chan, view_buf, fab_chan, init_cap);
    // The machine's init for the `machine-*` commands: the session
    // manager's `sysinit` when it gave one (an administrator's session),
    // else our own init — which IS the machine's for a system unit.
    workcmds.machine_init = if (setup.has(.sysinit)) setup.cap(.sysinit) else init_cap;
    workcmds.build_text = buildText;
    workcmds.log_h = log_h;
    // The kept log, read-only, and the log keeper's control endpoint: an
    // administrator's session hands them to the Logs app.
    workcmds.setupKept(if (setup.has(.logs)) setup.cap(.logs) else 0, if (setup.has(.logctl)) setup.cap(.logctl) else 0);
    fabcmds.log_h = log_h;
    // Always wired: `net-ifaces` answers an empty list without a view and
    // `net-admin` false without the control cap, so a settings page can
    // ask before it shows anything; the socket commands fail to attach.
    // A session app is handed the assets tier itself (roots, fonts),
    // never the disk root: its own view is its home. Taken before the
    // page host and TLS are wired, which read from it.
    if (setup.has(.assets)) {
        assets_chan = setup.cap(.assets);
        assets_buf = @ptrFromInt(fsc.attachBuf(assets_chan).va);
    }
    net = netcmds.Net.init(if (setup.has(.net)) setup.cap(.net) else 0);
    httpcmds.fs = &fs_ctx; // `fetch { to }` and file bodies go through the script's view
    httpcmds.log_h = log_h;
    syscmds.log_h = log_h;
    // `web-render`: page domains spawned from the store, brokered over
    // this script's network view; self-guards without a spawner.
    // `js-run`: script domains spawned from the store; self-guards
    // without a spawner.
    jscmds.setup(worker_spawner, &stores, view_chan, view_buf, log_h);
    if (net) |*n| {
        webrender.setup(worker_spawner, n, view_chan, view_buf, &stores, log_h);
        guicmds.setupPages(worker_spawner, n, if (assets_chan != 0) assets_chan else view_chan, if (assets_chan != 0) assets_buf else view_buf, assets_chan != 0, &stores, log_h, fab_chan);
        // The pages' storage persists under this program's own view when
        // it has one (a session app's home).
        if (view_chan != 0) guicmds.setStorageView(view_chan, view_buf);
    }
    if (setup.has(.net_control)) if (net) |*n| {
        n.control = setup.cap(.net_control);
    };
    if (setup.has(.locale)) localecmds.setup(setup.cap(.locale), log_h);
    if (setup.has(.keyboard_control)) keyboardcmds.setup(setup.cap(.keyboard_control));
    // The session's notice service, as this unit, and its control end:
    // each command says so when it was not given.
    noticecmds.setup(setup.cap(.notices), setup.cap(.noticectl), setup.cap(.noticeprefs));
    noticecmds.setupHub(setup.cap(.hubpost), setup.cap(.hubwatch), setup.cap(.init), workcmds.machine_init);
    if (setup.has(.conf)) confcmds.setup(setup.cap(.conf), log_h);
    // A script that may join a wireless network and holds the system's
    // settings writable keeps the networks it joins, as the serial
    // shell does (the first boot's setup; an administrator's Settings).
    if (net) |*n| if (n.control != 0 and confcmds.canStoreWifi()) {
        n.wifi_store = .{ .read = confcmds.wifiFileRead, .write = confcmds.wifiFileWrite };
    };
    @import("clipboard.zig").authority = setup.cap(.clip);
    @import("documentlaunch.zig").setup(setup.cap(.picker), init_cap, setup.cap(.display));
    @import("documentlaunch.zig").setupPictures(setup.cap(.pictures));
    @import("guipicture.zig").receiver = setup.cap(.documents);
    @import("guipicture.zig").log_h = log_h;
    pickcmds.setup(setup.cap(.picker), log_h);
    // The machine's lists of known-bad sites: the asking end (the
    // browser's) and the control end (an administrator's Settings).
    sitecmds.setup(setup.cap(.sitecheck), setup.cap(.sitecheck_control));
    // The documentation, for a program that was given it: its pages
    // are answered here when a page of its window asks for one.
    helpcmds.setup(setup.cap(.docs));
    if (helpcmds.available()) @import("webhost.zig").local = helpLocal;
    @import("documentlaunch.zig").log_h = log_h;
    @import("appsclient.zig").authority = init_cap;
    guicmds.output_control = setup.cap(.display_control);
    guicmds.pool_busy = poolBusy;
    if (setup.has(.display)) guicmds.setup(setup.cap(.display), log_h, setup.secret(), if (setup.has(.font)) setup.cap(.font) else 0, fab_chan);
    if (setup.has(.sess)) {
        sesscmds.setup(setup.cap(.sess), if (setup.has(.console)) setup.cap(.console) else 0);
        acctcmds.setup(setup.cap(.sess), sesscmds.page);
    }
    if (view_chan != 0) tlscmds.setRootsView(view_chan, view_buf);
    if (assets_chan != 0) tlscmds.setRootsAssetsView(assets_chan, assets_buf);
    tlscmds.setIdentity(setup.file(.cert) orelse "", setup.secret());
    if (fab_chan != 0) fab = .{ .chan = fab_chan };
    const path = setup.arg();
    if (path.len == 0) fail("setup", "no script path given");

    // A large script of the archive (Settings) may grow its arena and
    // its boxes further.
    if (!setup.arg_in_view and blob.len != 0) if (shared.marcFind(blob, path)) |t| if (t.len > big_script) {
        line_limit = big_line;
        box_pool.cap = big_chunks;
    };
    line_fba = lineArena();
    var interp = mshl.Interp.init(line_fba.allocator(), boxes(), .{ .ctx = @ptrCast(&host_ctx), .call = hostCall, .signature = hostSignature });
    // A script run as a program can be stopped, and a real one will
    // pass any number: its loops have no bound.
    interp.limits.loop_turns = null;
    interp.limits.call_depth = 1 << 20; // bounded by the stack, below
    interp.limits.stack_floor = usys.stackFloor(@frameAddress(), stack_pages, stack_reserve);
    interp.limits.stack_reserve = stack_reserve;
    interp.limits.stack_room = stack_room;
    interp.host.stack = .{ .ctx = usys.deep_stack.ctx, .take = usys.deep_stack.take, .give = usys.deep_stack.give };
    // The script. A path a user named (`run mshrun PATH`, or a script
    // typed as a command) is in the caller's view and only there: a file
    // in the boot archive with the same name is not the one they meant.
    // A unit's `script:` is an archive path, read from the archive when
    // the unit is granted it (a drill's script, even when the unit also
    // has a filesystem view for its data), else from the view.
    const text = if (setup.arg_in_view)
        (if (view_chan != 0) fscmds.readFile(&fs_ctx, &interp, path) catch fail(path, interp.err_msg) else fail(path, "no filesystem view was given to read it from"))
    else if (blob.len != 0 and shared.marcFind(blob, path) != null)
        shared.marcFind(blob, path).?
    else if (view_chan != 0)
        fscmds.readFile(&fs_ctx, &interp, path) catch fail(path, interp.err_msg)
    else
        shared.marcFind(blob, path) orelse fail(path, "not in the boot archive (and no view was given)");

    // The words after the path, as `$args` (a list of strings; empty when
    // there are none), so a script can be given what to work on.
    {
        var words: std.ArrayList(Value) = .empty;
        const rest = setup.argWords();
        if (rest.len > 0) {
            var wit = std.mem.splitScalar(u8, rest, 0);
            while (wit.next()) |w| words.append(line_fba.allocator(), .{ .str = w }) catch fail(path, "out of memory for its arguments");
        }
        interp.setVar("args", .{ .list = words.items }) catch fail(path, "out of memory for its arguments");
    }

    // A durable service (arg 3): the script IS the handler, and mshrun
    // serves WorkReq on its boot channel until init stops or restarts it.
    if (arg == 3) serveWorker(chan_h, text);

    // Every top-level statement's value is rendered as the prompt would
    // — for a human (the console, or the log). Given an `out`, the last
    // statement's value is the program's and the text is not made: a
    // program run by msh returns a value, like ls and ps.
    var out: std.ArrayList(u8) = .empty;
    const last = interp.evalScriptEach(text, &out, if (setup.has(.out)) null else emit) catch |e| {
        if (e == error.OutOfMemory) {
            // Which heap, and how full: the line arena or the box pool.
            const busy = poolBusy();
            const st: [4]usize = .{ box_pool.last_refused, box_pool.last_free_run, box_pool.last_busy, box_pool.peak };
            var msg: [320]u8 = undefined;
            const Epoch = @import("guieval.zig").Epoch;
            const refusal: ?mosslib.commit.Refusal = blk: {
                if (line_reg) |r| if (r.last_refusal) |x| break :blk x;
                break :blk box_pool.refused_commit;
            };
            fail(path, std.fmt.bufPrint(&msg, "out of memory (line heap {d}/{d} KB, box pool {d}/{d} chunks, last refused {d} chunks with a free run of {d} and {d} busy then, peak {d}; render scratch peak {d}/{d} KB, last refused {d} bytes{s}{s})", .{ line_fba.end / 1024, line_fba.limit / 1024, busy, poolUsed().len, st[0], st[1], st[2], st[3], Epoch.scratch_peak / 1024, Epoch.scratchSize() / 1024, Epoch.scratch_refused, if (refusal != null) "; a commit refused: " else "", if (refusal) |why| mosslib.commit.Region.refusalText(why) else "" }) catch "out of memory");
        }
        fail(path, switch (e) {
            error.Exit => "exit",
            else => interp.err_msg,
        });
    };
    if (setup.has(.out)) {
        var res = result.Result.init();
        if (last.isData() and !res.deliver(&setup, last)) fail(path, "the result does not fit the out buffer");
    }
    usys.exit(0);
}

/// The remote stage: serve one `run` on the channel the fabric spawned
/// us with. The buffer arrives with attach_buf (the fabric's twin of
/// the caller's); the script is buf[0..script_len], the input a data
/// literal after it; the value — data only — is written back at buf[0].
fn serveRemote(chan_h: u64) noreturn {
    var buf: ?[*]u8 = null;
    var buf_len: usize = 0;
    _ = usys.log(glog, "mshrun: remote stage up");
    line_fba = lineArena();
    var interp = mshl.Interp.init(line_fba.allocator(), boxes(), .{ .ctx = @ptrCast(&host_ctx), .call = hostCall, .signature = hostSignature });
    // A script run as a program can be stopped, and a real one will
    // pass any number: its loops have no bound.
    interp.limits.loop_turns = null;
    interp.limits.call_depth = 1 << 20; // bounded by the stack, below
    interp.limits.stack_floor = usys.stackFloor(@frameAddress(), stack_pages, stack_reserve);
    interp.limits.stack_reserve = stack_reserve;
    interp.limits.stack_room = stack_room;
    interp.host.stack = .{ .ctx = usys.deep_stack.ctx, .take = usys.deep_stack.take, .give = usys.deep_stack.give };
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) usys.exit(2);
        const req = shared.decodeMsg(shared.RunReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.warn(glog, "mshrun: remote stage: a message that is not a RunReq; refused");
            _ = usys.replyTyped(shared.RunResp, chan_h, .refused, 0);
            continue;
        };
        switch (req) {
            .attach_buf => {
                if (r.cap == 0) {
                    _ = usys.warn(glog, "mshrun: remote stage: attach_buf without a buffer; refused");
                    _ = usys.replyTyped(shared.RunResp, chan_h, .refused, 0);
                    continue;
                }
                const m = usys.shmMap(r.cap);
                _ = usys.capDrop(r.cap);
                if (m.err != .ok) {
                    var l: [64]u8 = undefined;
                    _ = usys.warn(glog, std.fmt.bufPrint(&l, "mshrun: remote stage: cannot map the buffer ({t}); refused", .{m.err}) catch "mshrun: cannot map");
                    _ = usys.replyTyped(shared.RunResp, chan_h, .refused, 0);
                    continue;
                }
                buf = @ptrFromInt(m.data[0]);
                buf_len = m.data[1] * 4096;
                _ = usys.replyTyped(shared.RunResp, chan_h, .ok, 0);
            },
            .run => |q| {
                const b = buf orelse {
                    _ = usys.replyTyped(shared.RunResp, chan_h, .refused, 0);
                    continue;
                };
                if (q.script_len + q.input_len > buf_len) {
                    _ = usys.replyTyped(shared.RunResp, chan_h, .refused, 0);
                    continue;
                }
                line_fba.reset();
                const script = line_fba.allocator().dupe(u8, b[0..q.script_len]) catch usys.exit(3);
                const in_text = line_fba.allocator().dupe(u8, b[q.script_len .. q.script_len + q.input_len]) catch usys.exit(3);
                const outcome = runStage(&interp, script, in_text);
                const text = switch (outcome) {
                    .value => |t| t,
                    .failed => |t| t,
                };
                const n = @min(text.len, buf_len);
                @memcpy(b[0..n], text[0..n]);
                _ = usys.replyTyped(shared.RunResp, chan_h, switch (outcome) {
                    .value => .{ .value = .{ .len = n } },
                    .failed => .{ .failed = .{ .len = n } },
                }, 0);
                // Keep serving: a one-shot `remote` caller tears the session
                // down after its answer (peer_dead ends us), while a caller
                // that holds the session — the fabric GUI — runs the stage
                // again per event, paying the domain spawn only once. Each
                // run reset the arena above, so runs do not accumulate.
            },
        }
    }
}

/// The worker stage: `spawn { handler }` in another domain. The buffer
/// arrives with attach_buf, the handler's source once, then each `call`
/// runs the handler with `$in` = the request and writes its value back.
/// The handler body is an ordinary script that reads `$in`, so every
/// call reuses `runStage`; a fresh interpreter per call keeps no state
/// between them. The worker loops until the channel closes (the caller
/// dropped or closed the handle) and then exits — no orphan.
var handler_src: [8 << 10]u8 = undefined;
var handler_len: usize = 0;

/// Serve `WorkReq` on `chan_h`. With `pinned` (a durable service unit,
/// arg 3), the handler is fixed to that source and the loop is a service
/// init supervises; without it, a spawned worker whose handler arrives
/// over the channel.
fn serveWorker(chan_h: u64, pinned: ?[]const u8) noreturn {
    var buf: ?[*]u8 = null;
    var buf_len: usize = 0;
    // An async `start` computes now and stashes its result in the buffer
    // for the next `collect`; these remember it across the two messages.
    var stashed = false;
    var stash_len: usize = 0;
    var stash_failed = false;
    // The doorbell (a notification the caller holds) and this worker's
    // bit in it: rung when a dispatch finishes, so a `select` wakes.
    var bell: u64 = 0;
    var bell_bit: u6 = 0;
    if (pinned) |src| {
        const n = @min(src.len, handler_src.len);
        @memcpy(handler_src[0..n], src[0..n]);
        handler_len = n;
        _ = usys.log(glog, "mshrun: service up");
    } else _ = usys.log(glog, "mshrun: worker up");
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) usys.exit(2);
        const req = shared.decodeMsg(shared.WorkReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
            continue;
        };
        switch (req) {
            .attach_buf => {
                if (r.cap == 0) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                const m = usys.shmMap(r.cap);
                _ = usys.capDrop(r.cap);
                if (m.err != .ok) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                buf = @ptrFromInt(m.data[0]);
                buf_len = m.data[1] * 4096;
                _ = usys.replyTyped(shared.WorkResp, chan_h, .ok, 0);
            },
            .attach_view => {
                if (r.cap == 0) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                view_chan = r.cap;
                view_buf = @ptrFromInt(fsc.attachBuf(view_chan).va);
                fs_ctx.root = view_chan;
                if (fsc.fsDerive(view_chan, view_buf, "img", true)) |own| {
                    stores[0] = .{ .chan = own, .buf = @ptrFromInt(fsc.attachBuf(own).va), .name = "your store" };
                }
                fs_ctx.stores = &stores;
                _ = usys.replyTyped(shared.WorkResp, chan_h, .ok, 0);
            },
            .attach_bell => |q| {
                if (r.cap == 0) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                bell = r.cap;
                bell_bit = @intCast(q.bit & 63);
                _ = usys.replyTyped(shared.WorkResp, chan_h, .ok, 0);
            },
            .handler => |q| {
                const b = buf orelse {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                };
                if (q.len > handler_src.len or q.len > buf_len) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                @memcpy(handler_src[0..q.len], b[0..q.len]);
                handler_len = q.len;
                _ = usys.replyTyped(shared.WorkResp, chan_h, .ok, 0);
            },
            .call => |q| {
                const b = buf orelse {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                };
                if (q.len > buf_len) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                const r2 = runJob(b, q.len, buf_len);
                _ = usys.replyTyped(shared.WorkResp, chan_h, if (r2.failed)
                    .{ .failed = .{ .len = r2.len } }
                else
                    .{ .value = .{ .len = r2.len } }, 0);
            },
            .attach_net => {
                if (r.cap == 0) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                net = netcmds.Net.init(r.cap);
                _ = net.?.attach();
                _ = usys.replyTyped(shared.WorkResp, chan_h, .ok, 0);
            },
            .serve => |q| {
                const b = buf orelse {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                };
                if (net == null or stashed) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                // Async, like dispatch: ack before serving so the caller can
                // hand other connections to other workers meanwhile — many
                // serve at once. The handler's value waits for `collect`,
                // and the doorbell lets the caller reap whoever finishes.
                _ = usys.replyTyped(shared.WorkResp, chan_h, .ok, 0);
                line_fba = lineArena();
                var interp = mshl.Interp.init(line_fba.allocator(), boxes(), .{ .ctx = @ptrCast(&host_ctx), .call = hostCall, .signature = hostSignature });
                // A script run as a program can be stopped, and a real
                // one will pass any number: its loops have no bound.
                interp.limits.loop_turns = null;
                interp.limits.call_depth = 1 << 20; // bounded by the stack, below
                interp.limits.stack_floor = usys.stackFloor(@frameAddress(), stack_pages, stack_reserve);
                interp.limits.stack_reserve = stack_reserve;
                interp.limits.stack_room = stack_room;
                interp.host.stack = .{ .ctx = usys.deep_stack.ctx, .take = usys.deep_stack.take, .give = usys.deep_stack.give };
                const sock = netcmds.socketValue(&interp, &net.?, q.idx) catch {
                    stash_len = 0;
                    stash_failed = true;
                    stashed = true;
                    if (bell != 0) _ = usys.notifySignal(bell, @as(u64, 1) << bell_bit);
                    continue;
                };
                const outcome = runHandlerWith(&interp, handler_src[0..handler_len], sock);
                const text = switch (outcome) {
                    .value => |t| t,
                    .failed => |t| t,
                };
                stash_len = @min(text.len, buf_len);
                @memcpy(b[0..stash_len], text[0..stash_len]);
                stash_failed = outcome == .failed;
                stashed = true;
                if (bell != 0) _ = usys.notifySignal(bell, @as(u64, 1) << bell_bit);
            },
            .dispatch => |q| {
                const b = buf orelse {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                };
                // One unclaimed result at a time; the caller collects before
                // starting again.
                if (stashed or q.len > buf_len) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                // Accept NOW, before running the handler, so the caller does
                // not block on the work — it goes on to start other workers
                // while this one computes. The result waits for `collect`.
                _ = usys.replyTyped(shared.WorkResp, chan_h, .ok, 0);
                const r2 = runJob(b, q.len, buf_len);
                stash_len = r2.len;
                stash_failed = r2.failed;
                stashed = true;
                // Ring the doorbell: a `select` waiting on this worker wakes.
                if (bell != 0) _ = usys.notifySignal(bell, @as(u64, 1) << bell_bit);
            },
            .collect => {
                if (!stashed) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                stashed = false;
                _ = usys.replyTyped(shared.WorkResp, chan_h, if (stash_failed)
                    .{ .failed = .{ .len = stash_len } }
                else
                    .{ .value = .{ .len = stash_len } }, 0);
            },
        }
    }
}

const StageOut = union(enum) { value: []const u8, failed: []const u8 };

/// Run a worker's handler on one request. Unlike the remote stage, the
/// handler runs as a function (its source wrapped in `fn { … }`) called
/// with the request as `$in`, so a `?` inside propagates out as the
/// handler's failure carrying the err's own value — `(err "boom")?`
/// answers the call `err boom`, not a top-level "unhandled err".
/// Run the handler on the request in `b[0..in_len]` and write its value
/// (a data literal, or the error text) back to `b`, returning its length
/// and whether it failed. A fresh interpreter per job keeps no state
/// between calls. Shared by `call` (sync) and `start` (async).
fn runJob(b: [*]u8, in_len: usize, buf_len: usize) struct { len: usize, failed: bool } {
    line_fba = lineArena();
    const in_text = line_fba.allocator().dupe(u8, b[0..in_len]) catch usys.exit(3);
    var interp = mshl.Interp.init(line_fba.allocator(), boxes(), .{ .ctx = @ptrCast(&host_ctx), .call = hostCall, .signature = hostSignature });
    // A script run as a program can be stopped, and a real one will
    // pass any number: its loops have no bound.
    interp.limits.loop_turns = null;
    interp.limits.call_depth = 1 << 20; // bounded by the stack, below
    interp.limits.stack_floor = usys.stackFloor(@frameAddress(), stack_pages, stack_reserve);
    interp.limits.stack_reserve = stack_reserve;
    interp.limits.stack_room = stack_room;
    interp.host.stack = .{ .ctx = usys.deep_stack.ctx, .take = usys.deep_stack.take, .give = usys.deep_stack.give };
    const outcome = runHandler(&interp, handler_src[0..handler_len], in_text);
    const text = switch (outcome) {
        .value => |t| t,
        .failed => |t| t,
    };
    const n = @min(text.len, buf_len);
    @memcpy(b[0..n], text[0..n]);
    return .{ .len = n, .failed = outcome == .failed };
}

fn runHandler(it: *mshl.Interp, src: []const u8, in_text: []const u8) StageOut {
    const in_val: Value = if (in_text.len == 0) .nothing else (it.parseData(in_text) catch return .{ .failed = "the input is not data" });
    const tin = mshl.tableize(it.arena, in_val) catch return .{ .failed = "out of memory" };
    return runHandlerWith(it, src, tin);
}

/// Run the handler with `$in` a pre-built value (a socket, for a serving
/// worker) rather than a data literal; the value it returns must be data.
fn runHandlerWith(it: *mshl.Interp, src: []const u8, tin: Value) StageOut {
    var wrapped: [handler_src.len + 8]u8 = undefined;
    if (src.len + 6 > wrapped.len) return .{ .failed = "the handler is too large" };
    @memcpy(wrapped[0..4], "fn {");
    @memcpy(wrapped[4 .. 4 + src.len], src);
    wrapped[4 + src.len] = '}';
    const fn_val = it.evalSource(wrapped[0 .. 5 + src.len]) catch return .{ .failed = "the handler does not parse" };
    var val = it.callValue(fn_val, &.{}, tin, null) catch |e| return .{ .failed = switch (e) {
        error.OutOfMemory => "out of memory",
        error.Exit => "exit",
        else => it.err_msg,
    } };
    // A `?` inside the handler returns the err from the function, so the
    // handler's value can be a result: an err is the call's failure (its
    // own value, not "unhandled"), an ok is unwrapped to its value.
    if (val == .result) {
        if (!val.result.ok) {
            var msg: std.ArrayList(u8) = .empty;
            mshl.renderInline(val.result.val, it.arena, &msg) catch return .{ .failed = "out of memory" };
            return .{ .failed = msg.items };
        }
        val = val.result.val;
    }
    if (!val.isData()) return .{ .failed = "the value is not data (functions, results, handles and bytes cannot cross)" };
    var text: std.ArrayList(u8) = .empty;
    mshl.writeData(val, it.arena, &text) catch return .{ .failed = "out of memory" };
    return .{ .value = text.items };
}

fn runStage(it: *mshl.Interp, script: []const u8, in_text: []const u8) StageOut {
    const in_val: Value = if (in_text.len == 0) .nothing else (it.parseData(in_text) catch return .{ .failed = "the input is not data" });
    it.setVar("in", mshl.tableize(it.arena, in_val) catch return .{ .failed = "out of memory" }) catch return .{ .failed = "out of memory" };
    var out: std.ArrayList(u8) = .empty;
    const last = it.evalScript(script, &out) catch |e| return .{ .failed = switch (e) {
        error.OutOfMemory => "out of memory",
        error.Exit => "exit",
        else => it.err_msg,
    } };
    if (!last.isData()) return .{ .failed = "the value is not data (functions, results, handles and bytes cannot cross)" };
    var text: std.ArrayList(u8) = .empty;
    mshl.writeData(last, it.arena, &text) catch return .{ .failed = "out of memory" };
    return .{ .value = text.items };
}
