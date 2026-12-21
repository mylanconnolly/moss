//! msh — the moss shell. An ordinary user process holding exactly the
//! capabilities a developer console needs: a console channel (virtio
//! console driver), a filesystem view (the same badged view protocol as
//! everyone else), an init front channel (service control), and a
//! spawner cap (kernel introspection and `run`).
//!
//! The language is mshl (lib/mshl.zig): pipelines carry VALUES — records
//! and tables from typed IPC — and text exists only when a value is
//! rendered here for the human. msh is the interpreter's host: every
//! command below turns a typed reply into a value; the language does the
//! rest (where/sort-by/select/get, let/if/for/while, redirection).
//!
//! Startup: msh takes its world over its boot channel (BootReq caps
//! tagged console, view, init, fabric), then prints the banner and hands
//! the console to the line editor.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const fsc = @import("fsclient.zig");
const loader = @import("loader.zig");
const tty = @import("tty.zig");
const lineedit = @import("lineedit.zig");
const boot = @import("boot.zig");
const fscmds = @import("fscmds.zig");
const netcmds = @import("netcmds.zig");
const workcmds = @import("workcmds.zig");
const httpcmds = @import("httpcmds.zig");
const webcmds = @import("webcmds.zig");
const tlscmds = @import("tlscmds.zig");
const fabcmds = @import("fabcmds.zig");
const syscmds = @import("syscmds.zig");
const mosslib = @import("mosslib");
const acctcmds = @import("acctcmds.zig");
const calccmds = @import("calccmds.zig");
const noticecmds = @import("noticecmds.zig");
const mshl = mosslib.mshl;
const notice = mosslib.notice;
const Value = mshl.Value;
const Target = fscmds.Target;
const pathArg = fscmds.pathArg;
const intOf = fscmds.intOf;
const record = fscmds.record;
const baseName = fscmds.baseName;
const is = fscmds.is;
const joinPath = fscmds.joinPath;
const statRecord = fscmds.statRecord;
const readFileVia = fscmds.readFileVia;
const writeFileVia = fscmds.writeFileVia;
const progload = @import("progload.zig");
const Program = progload.Program;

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
const stack_room = 8 << 20;

comptime {
    asm (usys.imageHeaderStack("shell", stack_pages));
}

pub const panic = std.debug.FullPanic(uPanic);

/// A panic says what it was on the log before the exit: a silent 255
/// from an essential unit reads as a hang from the console.
fn uPanic(msg: []const u8, _: ?usize) noreturn {
    var buf: [200]u8 = undefined;
    const pre = "panic: ";
    @memcpy(buf[0..pre.len], pre);
    const n = @min(msg.len, buf.len - pre.len);
    @memcpy(buf[pre.len .. pre.len + n], msg[0..n]);
    _ = usys.warn(glog, buf[0 .. pre.len + n]);
    usys.exit(255);
}

// Grant slots (insert order log -> chan -> spawner).
const spawner_h: u64 = @bitCast(shared.Handle{ .slot = 2, .generation = 1 });

var cons_chan: u64 = 0;
var cons_buf: u64 = 0; // 1-page byte buffer shared with the console driver
var cons_shm_h: u64 = 0; // its cap: run tools get the same buffer
var fs_chan: u64 = 0;
var fs_buf: [*]u8 = undefined;
var init_chan: u64 = 0;
var fab_chan: u64 = 0;
var fab_buf: u64 = 0; // attached lazily on first `nodes`
var glog: u64 = 0;
var run_stage: loader.Stage = undefined;
// The result buffer run programs write their value into (data literal).
var run_out_h: u64 = 0;
var run_out_va: u64 = 0;
/// The program stores `run` consults, in order: the user's own — `img/`
/// in the filesystem this shell holds (a home, or the system volume)
/// — then the system's, a read-only view handed over as `store`. A
/// session gets the system store from the manager; the home's img/ is
/// the user's to fill (`install`).
const Store = fscmds.Store;
var own_store: ?Store = null;
var sys_store: ?Store = null;
/// The two, in the order `use NAME` consults them.
var stores: [2]?Store = .{ null, null };
/// The session manager's channel (a session's own badged copy), for
/// sharing; absent in the system shell.
var sess_chan: u64 = 0;
var sess_buf: [*]u8 = undefined;
var sess_attached = false;
/// The page this shell shares with the session manager, for the
/// account commands (acctcmds).
fn sessPage() ?[*]u8 {
    return if (sess_attached) sess_buf else null;
}
/// Views other users shared and this shell accepted, addressed as
/// `@name/path`. A revoked or dead share fails its calls; `accept-share`
/// again replaces a dead mount of the same name.
const max_mounts = 8;
const Mount = struct { used: bool = false, name: [16]u8 = @splat(0), len: usize = 0, chan: u64 = 0, buf: [*]u8 = undefined };
var mounts: [max_mounts]Mount = @splat(.{});

/// The shared file commands resolve paths through `target` (this
/// shell's filesystem, or a mounted share).
var fs_ctx = fscmds.Fs{ .resolve = target, .root = 0 };
/// The network, when this shell's unit gives a `net` view.
var net: ?netcmds.Net = null;
var fab_ctx: fabcmds.Fab = .{ .chan = 0 };

fn targetOf(path: []const u8) ?Target {
    if (path.len == 0 or path[0] != '@') return .{ .chan = fs_chan, .buf = fs_buf, .path = path };
    var end: usize = 1;
    while (end < path.len and path[end] != '/') end += 1;
    const name = path[1..end];
    for (&mounts) |*m| {
        if (m.used and is(m.name[0..m.len], name)) return .{ .chan = m.chan, .buf = m.buf, .path = if (end < path.len) path[end + 1 ..] else "" };
    }
    return null;
}

fn target(it: *mshl.Interp, path: []const u8) mshl.Error!Target {
    return targetOf(path) orelse it.fail("no such share: {s} (`shares` lists offers; `accept-share NAME` mounts one)", .{path});
}
const run_out_pages: u64 = 8;

// The interpreter's memory: a per-line arena (reset before every line)
// and a pool the interpreter's boxes — what `let` and `def` bind — are
// allocated from and returned to. Both reserved (`usys.reserved`;
// DESIGN, "Committed memory"): committed as they grow, a refused commit
// the interpreter's out of memory, so the shell is charged for what
// its lines have used, not 3 MB at spawn.
var heap_line: [2 << 20]u8 align(4096) linksection(usys.reserved) = undefined;
var line_bits: [mosslib.commit.Region.bitsFor(heap_line.len)]u64 = undefined;
var line_reg: mosslib.commit.Region = undefined;
var line_fba: mosslib.commit.Bump = undefined;
const BoxPool = mosslib.pool.Grown(256, 4096);
var box_mem: [BoxPool.bytes]u8 align(4096) linksection(usys.reserved) = undefined;
var box_bits: [mosslib.commit.Region.bitsFor(BoxPool.bytes)]u64 = undefined;
var box_reg: mosslib.commit.Region = undefined;
var box_pool: BoxPool = .{};
var interp: mshl.Interp = undefined;
var host_ctx: u8 = 0;

export fn umain(log_h: u64, boot_chan: u64, arg: u64) callconv(.c) noreturn {
    glog = log_h;
    front_door = arg & 0xff == 1;

    // Our world arrives over the boot channel: console, fs view, init
    // front, fabric.
    const setup = boot.take(boot_chan);
    cons_chan = setup.cap(.console);
    fs_chan = setup.cap(.view);
    fs_ctx.root = fs_chan;
    httpcmds.fs = &fs_ctx;
    httpcmds.log_h = log_h;
    syscmds.log_h = log_h;
    for (&syscmds.sensor_caps, 0..) |*c, i| c.* = setup.capAt(.sensors, i);
    for (&syscmds.usb_caps, 0..) |*c, i| c.* = setup.capAt(.usb, i);
    if (setup.has(.firmware)) syscmds.firmware = setup.cap(.firmware);
    init_chan = setup.cap(.init);
    fab_chan = setup.cap(.fabric);
    fab_ctx.chan = fab_chan;
    if (setup.has(.net)) net = netcmds.Net.init(setup.cap(.net));
    if (setup.has(.docs)) {
        docs_chan = setup.cap(.docs);
        docs_buf = @ptrFromInt(fsc.attachBuf(docs_chan).va);
    }
    // The network service's control endpoint, where this shell is
    // given it: interfaces configured, a wireless network joined.
    if (setup.has(.net_control)) if (net) |*n| {
        n.control = setup.cap(.net_control);
        n.ask_hidden = askHidden;
        // With the system's settings writable too, the networks it
        // joins are saved there.
        if (setup.has(.conf)) {
            attachConf(setup.cap(.conf));
            n.wifi_store = .{ .read = wifiFileRead, .write = wifiFileWrite };
        }
    };
    // The system's settings, on the serial line's shell: the default
    // time zone, which the console writes the log's times in.
    if (front_door and setup.has(.conf)) attachConf(setup.cap(.conf));
    tlscmds.setIdentity(setup.file(.cert) orelse "", setup.secret());
    // The session's notice service, as this unit (a script typed or
    // sourced here posts as the terminal), when the unit file gives it.
    noticecmds.setup(setup.cap(.notices), setup.cap(.noticectl), setup.cap(.noticeprefs));
    noticecmds.setupHub(setup.cap(.hubpost), setup.cap(.hubwatch), setup.cap(.init), if (setup.has(.sysinit)) setup.cap(.sysinit) else 0);
    // The fabric is optional: a user session has none.
    if (cons_chan == 0 or fs_chan == 0 or init_chan == 0) usys.exit(140);

    // Console byte buffer.
    const s = usys.shmCreate(1);
    if (s.err != .ok) usys.exit(141);
    const m = usys.shmMap(s.data[0]);
    if (m.err != .ok) usys.exit(142);
    cons_buf = m.data[0];
    cons_shm_h = s.data[0];
    switch (usys.callTyped(shared.ConsReq, shared.ConsResp, cons_chan, .setup, s.data[0])) {
        .ok => {},
        .err => usys.exit(143),
    }
    tty.init(cons_chan, cons_buf);
    run_stage = loader.Stage.init(loader.Stage.default_pages) orelse usys.exit(147);
    {
        const o = usys.shmCreate(run_out_pages);
        if (o.err != .ok) usys.exit(148);
        const om = usys.shmMap(o.data[0]);
        if (om.err != .ok) usys.exit(149);
        run_out_h = o.data[0];
        run_out_va = om.data[0];
    }

    // Filesystem view buffer.
    const b = fsc.attachBuf(fs_chan);
    fs_buf = @ptrFromInt(b.va);
    // The trust roots are read through the same buffer: a view has one
    // attached buffer, and a second attach replaces the first.
    tlscmds.setRootsView(fs_chan, fs_buf);
    if (fsc.fsDerive(fs_chan, fs_buf, "img", false)) |v| {
        own_store = .{ .chan = v, .buf = @ptrFromInt(fsc.attachBuf(v).va), .name = "your store" };
    }
    const store_chan = setup.cap(.store);
    if (store_chan != 0) {
        sys_store = .{ .chan = store_chan, .buf = @ptrFromInt(fsc.attachBuf(store_chan).va), .name = "the system store" };
    }
    stores = .{ own_store, sys_store };
    fs_ctx.stores = &stores;
    // Workers are the shell's agents: hand them its filesystem view and
    // the system store, so a `spawn`ed handler can read files and `use`.
    workcmds.setup(spawner_h, loadWorkerStage, fs_chan, fs_buf, fab_chan, init_chan);
    workcmds.ask = askConsole;
    workcmds.tell = tellConsole;
    httpcmds.on_progress = progressConsole;
    sess_chan = setup.cap(.sess);
    if (sess_chan != 0) {
        const sh = usys.shmCreate(1);
        const sm = if (sh.err == .ok) usys.shmMap(sh.data[0]) else sh;
        if (sh.err != .ok or sm.err != .ok) usys.exit(150);
        sess_buf = @ptrFromInt(sm.data[0]);
        sess_attached = true;
        switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .attach_buf, sh.data[0])) {
            .ok => {},
            .err => usys.exit(151),
        }
        acctcmds.setup(sess_chan, sessPage);
    }

    line_reg = usys.reservedRegion(&heap_line, &line_bits);
    line_reg.step = 64 << 10;
    line_fba = mosslib.commit.Bump.init(&line_reg, heap_line.len);
    box_reg = usys.reservedRegion(&box_mem, &box_bits);
    box_reg.step = 64 << 10;
    box_pool.region = &box_reg;
    interp = mshl.Interp.init(line_fba.allocator(), box_pool.allocator(), .{
        .ctx = @ptrCast(&host_ctx),
        .call = hostCall,
        .signature = hostSignature,
        .interrupted = interrupted,
    });
    // Calls that wait for their answer are bounded by the stack this
    // image has (see the header above), not by a count that cannot
    // know what a call costs.
    interp.limits.call_depth = 1 << 20;
    interp.limits.stack_floor = usys.stackFloor(@frameAddress(), stack_pages, stack_reserve);
    interp.limits.stack_reserve = stack_reserve;
    interp.limits.stack_room = stack_room;
    interp.host.stack = .{ .ctx = usys.deep_stack.ctx, .take = usys.deep_stack.take, .give = usys.deep_stack.give };

    // A script sourced here has no words after its path; `$args` is
    // empty, as in one run with none (user/mshrun.zig).
    interp.setVar("args", .{ .list = &.{} }) catch {};
    if (front_door) {
        consoleZone();
        signIn();
    }
    _ = usys.log(log_h, "msh: up, serving the console");
    tty.out("\r\nmoss shell — 'help' lists commands; tab completes; pipelines carry tables\r\n");
    startup();
    repl();
}

/// The startup script: conf/msh/startup.msh on the volume if the admin
/// wrote one, else the archive's boot/conf/msh/startup.msh. Runs in the
/// same interpreter, so its variables and functions are the session's.
fn startup() void {
    line_fba.reset();
    for ([_][]const u8{ "conf/msh/startup.msh", "boot/conf/msh/startup.msh" }) |path| {
        const text = fscmds.readFile(&fs_ctx, &interp, path) catch continue;
        runScript(text);
        return;
    }
}

fn runScript(text: []const u8) void {
    var out: std.ArrayList(u8) = .empty;
    if (interp.evalScript(text, &out)) |_| {
        printText(out.items);
    } else |e| switch (e) {
        error.Exit => usys.exit(0),
        error.OutOfMemory => tty.out("script: out of memory\r\n"),
        else => {
            tty.out("script error: ");
            tty.out(interp.err_msg);
            tty.out("\r\n");
        },
    }
}

/// Where the lines typed here are kept between sessions: a file in
/// this shell's own view of the filesystem (a session's is its home).
/// The editor holds the history; this program only carries it to and
/// from the file.
const history_path = "state/msh.history";
var editor: lineedit.Editor = .{
    .io = .{ .ctx = @ptrCast(&host_ctx), .read = edRead, .write = edWrite, .complete = edComplete },
    .prompt = "msh> ",
    // A line that changes a passphrase holds two of them, and one that
    // joins a wireless network may hold one.
    .unkept = &.{ "passwd", "wifi-join", "user-add" },
};
var history_kept = true;

fn loadHistory() void {
    if (fs_chan == 0) return;
    line_fba.reset();
    // No file yet is a shell that has kept nothing: no line for it.
    const text = switch (fscmds.readFileViaR(&interp, fs_chan, fs_buf, history_path) catch return) {
        .text => |t| t,
        .err => return,
    };
    editor.loadHistory(text);
}

/// The history as it now is, to its file. A shell that cannot write it
/// says so once and goes on with what it remembers.
fn keepHistory() void {
    if (fs_chan == 0 or !history_kept or !editor.takeChanged()) return;
    switch (fscmds.writeFileViaR(fs_chan, fs_buf, history_path, editor.history())) {
        .ok => {},
        .err => |e| {
            history_kept = false;
            tty.out("msh: the history is not kept past this session: cannot write " ++ history_path ++ " (");
            tty.out(@tagName(e));
            tty.out(")\r\n");
        },
    }
}

fn repl() noreturn {
    loadHistory();
    var line: [lineedit.max_line]u8 = undefined;
    while (true) {
        const n = editor.readLine(&line);
        keepHistory();
        const src = trim(line[0..n]);
        if (src.len == 0) continue;
        line_fba.reset();
        const began = usys.nowMs();
        var failed: ?[]const u8 = null;
        if (interp.run(src)) |v| {
            printText(interp.out.items);
            // A command that answered `err WHY` failed, as one that
            // stopped with an error line did.
            if (v == .result and !v.result.ok) failed = if (v.result.val == .str) v.result.val.str else "it answered err";
        } else |e| switch (e) {
            error.Exit => {
                tty.out("bye\r\n");
                usys.exit(0);
            },
            error.OutOfMemory => {
                tty.out("error: out of memory: the line's values did not fit in what one line may use (2 MB)\r\n");
                failed = "out of memory";
            },
            error.Syntax, error.Runtime => {
                tty.out("error: ");
                tty.out(interp.err_msg);
                tty.out("\r\n");
                failed = interp.err_msg;
            },
        }
        const took = usys.nowMs() -| began;
        sayTook(took);
        longCommandDone(src, took, failed);
    }
}

/// How long the line took, said under its output when it was long enough
/// to wonder about: a second or more. The prompt itself stays `msh> `
/// (scripts and drills read it); this is the wall time between Enter and
/// the prompt's return, the one measure a person at the prompt has.
fn sayTook(ms: u64) void {
    if (ms < 1000) return;
    var buf: [48]u8 = undefined;
    const text = if (ms < 60_000)
        std.fmt.bufPrint(&buf, "took {d}.{d} s\r\n", .{ ms / 1000, (ms % 1000) / 100 })
    else
        std.fmt.bufPrint(&buf, "took {d} min {d} s\r\n", .{ ms / 60_000, (ms % 60_000) / 1000 });
    tty.out(text catch return);
}

// ------------------------------------------------------------ long commands
//
// The Terminal says when a long command typed at its prompt finishes and
// the person is not looking: a notice, posted on the `notices` end this
// shell's unit was given (so it is the Terminal's, stamped `terminal` by
// the service). The shell knows the command, how long it took and how it
// ended; the window, and so the focus, is the terminal emulator's, a
// separate domain behind the console channel, and the shell asks it
// there (`ConsReq.focused`). Only lines typed here: a sourced script's
// inner commands and a unit's script never come through this loop. No
// `notices` end (a serial console's shell), or a console that cannot say
// (no window): nothing, and nothing said, since nobody asked for it.

/// How long a command must take, in seconds, before its end is told
/// (0: never). The Terminal's own setting: `notify_after` in
/// `conf/terminal.msh` of this shell's view (a session's: the home),
/// over the schema's default. Read when a long command ends, so a
/// change in Settings holds from the next command.
const terminal_conf = "conf/terminal.msh";
const terminal_schema = "{ notify_after: 10 }";
var conf_warned = false;
var refusal_logged = false;
var finished_count: u64 = 0;

fn notifyAfter() u64 {
    const sys = interp.parseData(terminal_schema) catch return 10;
    var user: ?mshl.Record = null;
    switch (fscmds.readFileViaR(&interp, fs_chan, fs_buf, terminal_conf) catch return 10) {
        .text => |t| {
            const v = interp.parseData(t) catch null;
            if (v != null and v.? == .record) user = v.?.record else if (!conf_warned) {
                conf_warned = true;
                _ = usys.warn(glog, "msh: " ++ terminal_conf ++ " is not a record of settings; its defaults hold");
            }
        },
        .err => {},
    }
    const eff = mosslib.settings.merge(interp.arena, sys.record, user, &.{}) catch return 10;
    const v = eff.get("notify_after") orelse return 10;
    return switch (v) {
        .int => |n| @intCast(std.math.clamp(n, 0, 7 * 24 * 3600)),
        else => 10,
    };
}

/// Whether the console's window has the focus: null when the console
/// cannot say (it has no window).
fn consoleFocused() ?bool {
    return switch (usys.callTyped(shared.ConsReq, shared.ConsResp, cons_chan, .focused, 0)) {
        .ok => |rep| switch (rep) {
            .n => |x| x.n != 0,
            else => null,
        },
        .err => null,
    };
}

fn longCommandDone(src: []const u8, elapsed_ms: u64, failed: ?[]const u8) void {
    if (!noticecmds.posterHeld() or elapsed_ms < 1000) return;
    const threshold = notifyAfter();
    if (threshold == 0 or elapsed_ms < threshold * 1000) return;
    const focused = consoleFocused();
    var lb: [160]u8 = undefined;
    if (!notice.longCommandPosts(elapsed_ms, threshold, focused)) {
        if (focused != null) _ = usys.log(glog, std.fmt.bufPrint(&lb, "msh: a long command ended in the focused window ({d} ms); no notice", .{elapsed_ms}) catch "msh: a long command ended in the focused window");
        return;
    }
    var tb: [notice.max_title]u8 = undefined;
    var bb: [notice.max_body]u8 = undefined;
    const text = notice.longCommandText(&tb, &bb, src, elapsed_ms, failed);
    finished_count += 1;
    var kb: [24]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "finished-{d}", .{finished_count}) catch "";
    switch (noticecmds.hostPost(.{ .title = text.title, .body = text.body, .key = key })) {
        .id => |id| _ = usys.log(glog, std.fmt.bufPrint(&lb, "msh: a long command ended unwatched ({d} ms, {s}); notice #{d}", .{ elapsed_ms, if (failed != null) "failed" else "ok", id }) catch "msh: a long command ended unwatched"),
        .refused => |why| if (!refusal_logged) {
            refusal_logged = true;
            _ = usys.warn(glog, std.fmt.bufPrint(&lb, "msh: the notice service refused a long command's notice ({s}); not said again", .{why}) catch "msh: the notice service refused a long command's notice");
        },
    }
}

/// Console output: '\n' becomes "\r\n".
fn printText(text: []const u8) void {
    tty.text(text);
}

// ------------------------------------------------------------ editor io

fn edRead(_: *anyopaque, buf: []u8) usize {
    // What was typed while the last line ran comes first.
    if (ahead_len > 0) {
        const n = @min(buf.len, ahead_len);
        @memcpy(buf[0..n], ahead[0..n]);
        std.mem.copyForwards(u8, ahead[0 .. ahead_len - n], ahead[n..ahead_len]);
        ahead_len -= n;
        return n;
    }
    const got = consRead(@min(buf.len, 64));
    const src: [*]const volatile u8 = @ptrFromInt(cons_buf);
    for (0..got) |i| buf[i] = src[i];
    return got;
}

/// Keys typed while a line runs. The interpreter asks now and then
/// whether to stop (`interrupted`), and the only way to know is to look
/// at what has been typed: a Ctrl-C stops the line and takes what was
/// typed before it along; anything else is kept for the next prompt.
var ahead: [256]u8 = undefined;
var ahead_len: usize = 0;
/// A console that will not say what is typed without waiting cannot be
/// asked; a line on it runs to its end or its limit, as before.
var can_look = true;

fn interrupted(_: *anyopaque) bool {
    if (!can_look) return false;
    const got = switch (usys.callTyped(shared.ConsReq, shared.ConsResp, cons_chan, .{ .take = .{ .max = 64 } }, 0)) {
        .ok => |rep| switch (rep) {
            .n => |x| @min(x.n, 64),
            else => {
                can_look = false;
                return false;
            },
        },
        .err => {
            can_look = false;
            return false;
        },
    };
    const src: [*]const volatile u8 = @ptrFromInt(cons_buf);
    for (0..got) |i| {
        const c = src[i];
        if (c == 0x03) {
            ahead_len = 0;
            tty.out("^C\r\n");
            return true;
        }
        if (ahead_len < ahead.len) {
            ahead[ahead_len] = c;
            ahead_len += 1;
        }
    }
    return false;
}

fn edWrite(_: *anyopaque, bytes: []const u8) void {
    tty.out(bytes);
}

/// `confirm`: the text, then "[y/N]", then a line from the console.
/// Yes is a line that starts with y.
fn askConsole(question: []const u8) bool {
    printText(question);
    tty.out(" [y/N] ");
    var first: u8 = 0;
    var typed: usize = 0;
    while (true) {
        const got = consRead(1);
        if (got == 0) continue;
        const c = @as(*const volatile u8, @ptrFromInt(cons_buf)).*;
        if (c == '\r' or c == '\n') break;
        if (c == 0x7f or c == 8) {
            if (typed > 0) {
                typed -= 1;
                tty.out("\x08 \x08");
            }
            continue;
        }
        if (c < 0x20) continue;
        if (typed == 0) first = c;
        typed += 1;
        tty.out(&.{c});
    }
    tty.out("\r\n");
    return typed > 0 and (first == 'y' or first == 'Y');
}

// ------------------------------------------------------- the front door
//
// A shell that is not inside a session (`arg` 1: the serial console's)
// holds the system's own authority: the whole filesystem, the network's
// control, the installer. So before its prompt it asks who is there,
// and only an administrator gets through. It does not judge that
// itself: the session manager holds the records, and is asked
// (`SessReq.check`) over the channel this shell's unit is given. On a
// machine nobody has an account on, the first is made here, as it is
// at a screen's first boot, by the same request. Nothing typed here
// goes through the line editor, so none of it is in the history.

var front_door = false;

fn sessAsk(req: shared.SessReq) shared.SessResp {
    return switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, req, 0)) {
        .ok => |r| r,
        .err => .{ .sess_err = .{ .code = 1 } },
    };
}

/// A line from the console, shown as it is typed: its length.
fn askShown(prompt: []const u8, out: []u8) usize {
    printText(prompt);
    var n: usize = 0;
    while (true) {
        if (consRead(1) == 0) continue;
        const c = @as(*const volatile u8, @ptrFromInt(cons_buf)).*;
        if (c == '\r' or c == '\n') break;
        if (c == 0x7f or c == 8) {
            if (n > 0) {
                n -= 1;
                tty.out("\x08 \x08");
            }
            continue;
        }
        if (c < 0x20 or c >= 0x7f or n == out.len) continue;
        out[n] = c;
        n += 1;
        tty.out(out[n - 1 .. n]);
    }
    tty.out("\r\n");
    return n;
}

/// Returns when an administrator has signed in, or has just been made.
fn signIn() void {
    if (sess_chan == 0) {
        _ = usys.warn(glog, "msh: this console's shell was given no session manager to ask; it will not open without one");
        tty.out("\r\nThis console cannot check who is there (no session manager). It stays shut.\r\n");
        while (true) usys.sleepMs(60_000);
    }
    var name: [16]u8 = undefined;
    // A passphrase is 1 to 256 bytes, as the session manager takes it.
    // These held 128 until 2026-12-12: a longer one was cut short here
    // and never matched.
    var pass: [256]u8 = undefined;
    var again: [256]u8 = undefined;
    defer @memset(&pass, 0);
    defer @memset(&again, 0);
    while (true) {
        const anyone = switch (sessAsk(.enrolled)) {
            .ok => true,
            .denied => false,
            else => {
                tty.out("\r\nThe session manager did not answer. Trying again.\r\n");
                usys.sleepMs(2000);
                continue;
            },
        };
        if (!anyone) {
            tty.out("\r\nNo one has an account on this machine yet.\r\nCreate the first. It will be an administrator.\r\n");
            const nn = askShown("name: ", &name);
            const pn = askHidden("passphrase: ", &pass);
            const an = askHidden("again: ", &again);
            if (nn == 0 or pn == 0) {
                tty.out("A name and a passphrase are both needed.\r\n");
                continue;
            }
            if (pn != an or !std.mem.eql(u8, pass[0..pn], again[0..an])) {
                tty.out("Those two passphrases were not the same.\r\n");
                continue;
            }
            // The same question the graphical first boot asks.
            var size: [24]u8 = undefined;
            const sn = askShown("largest their files may grow to, such as 20gb (Enter: all the disk's free space): ", &size);
            const disk_kb = shared.sizes.parseKb(size[0..sn]) orelse {
                tty.out("A size is written like 20gb or 500mb.\r\n");
                continue;
            };
            if (disk_kb != 0 and disk_kb < 16 << 10) {
                tty.out("A home is at least 16mb.\r\n");
                continue;
            }
            const made = sessAsk(.{ .add_user = .{ .name = sessWord(0, name[0..nn]), .pass = sessWord(512, pass[0..pn]), .policy = shared.userPolicy(true, disk_kb) } });
            @memset(sess_buf[0..1024], 0);
            switch (made) {
                .ok => return,
                .denied => tty.out("This machine has an account now.\r\n"),
                .sess_err => |e| tty.out(if (e.code == 6) "That name cannot be used (lowercase letters, digits, - and _).\r\n" else "The account could not be written.\r\n"),
                else => tty.out("Refused.\r\n"),
            }
            continue;
        }
        tty.out("\r\nThis is the system's console. An administrator signs in.\r\n");
        const nn = askShown("administrator: ", &name);
        const pn = askHidden("that account's passphrase: ", &pass);
        if (nn == 0) continue;
        const rep = sessAsk(.{ .check = .{ .name = sessWord(0, name[0..nn]), .pass = sessWord(512, pass[0..pn]) } });
        @memset(sess_buf[0..1024], 0);
        if (rep == .ok) return;
        tty.out("Not signed in.\r\n");
    }
}

/// A line from the console that is not shown as it is typed (a
/// passphrase): its length. Nothing of it is kept anywhere here.
fn askHidden(prompt: []const u8, out: []u8) usize {
    printText(prompt);
    var n: usize = 0;
    while (true) {
        const got = consRead(1);
        if (got == 0) continue;
        const c = @as(*const volatile u8, @ptrFromInt(cons_buf)).*;
        if (c == '\r' or c == '\n') break;
        if (c == 0x7f or c == 8) {
            n -|= 1;
            continue;
        }
        // Ctrl-C and Ctrl-U: start over with nothing.
        if (c == 3 or c == 0x15) n = 0;
        if (c < 0x20) continue;
        if (n < out.len) {
            out[n] = c;
            n += 1;
        }
    }
    @as(*volatile u8, @ptrFromInt(cons_buf)).* = 0;
    tty.out("\r\n");
    return n;
}

/// The saved wireless networks' file, in the system's settings (the
/// `conf` view: conf/app on the system volume).
var conf_chan: u64 = 0;
var conf_buf: [*]u8 = undefined;

fn attachConf(cap: u64) void {
    if (conf_chan != 0) return;
    const ab = fsc.attachBuf(cap);
    if (ab.va == 0) return;
    conf_chan = cap;
    conf_buf = @ptrFromInt(ab.va);
}

/// The serial line's log times: tell the console the system's default
/// time zone (the `timezone` setting's `default`), with the zone's data
/// from the time zone database the locale service reads
/// (assets/locale/tz.db, through this shell's view), so the console
/// driver writes the kernel's UTC stamps in it. The console belongs to
/// no user, so it is the system's zone, never a session's. Said in the
/// log either way: which zone, or why the times stay UTC.
fn consoleZone() void {
    var why: []const u8 = "";
    defer if (why.len > 0) {
        var b: [160]u8 = undefined;
        _ = usys.log(glog, std.fmt.bufPrint(&b, "msh: the console's log times stay UTC: {s}", .{why}) catch "msh: the console's log times stay UTC");
    };
    if (conf_chan == 0) {
        why = "this shell was given no system settings";
        return;
    }
    var tb: [512]u8 = undefined;
    const text = fsc.readWhole(conf_chan, conf_buf, "timezone.msh", &tb) orelse {
        why = "the system has no time zone setting";
        return;
    };
    line_fba.reset();
    const v = interp.parseData(text) catch {
        why = "the time zone setting does not read";
        return;
    };
    const name: []const u8 = switch (v) {
        .record => |r| if (r.get("default")) |d| (if (d == .str) d.str else "") else "",
        else => "",
    };
    if (name.len == 0 or name.len > 48) {
        why = "the time zone setting names no default";
        return;
    }
    if (std.mem.eql(u8, name, "UTC")) {
        why = "the system's default zone is UTC";
        return;
    }
    // The database, read into pages of its own for the moment it is
    // wanted (194 KB: no shell keeps it).
    const db_pages = 64;
    const dbs = usys.shmCreate(db_pages);
    if (dbs.err != .ok) {
        why = "no memory to read the time zone database";
        return;
    }
    defer _ = usys.capDrop(dbs.data[0]);
    const dbm = usys.shmMap(dbs.data[0]);
    if (dbm.err != .ok) {
        why = "no memory to read the time zone database";
        return;
    }
    defer _ = usys.shmUnmap(dbm.data[0]);
    const dbuf: [*]u8 = @ptrFromInt(dbm.data[0]);
    const bytes = fsc.readWhole(fs_chan, fs_buf, "assets/locale/tz.db", dbuf[0 .. db_pages * 4096]) orelse {
        why = "the time zone database (assets/locale/tz.db) could not be read";
        return;
    };
    const db = shared.tz.Db.parse(bytes) catch {
        why = "the time zone database does not read";
        return;
    };
    const found = db.find(name) orelse {
        why = "the system's default zone is not in the time zone database";
        return;
    };
    // Its own bytes only (a zone's data runs on to the file's end).
    const zone = found.own() orelse {
        why = "the zone's data in the time zone database does not read";
        return;
    };
    const need = 2 + zone.name.len + 4 + zone.data.len;
    const pages = (need + 4095) / 4096;
    const zs = usys.shmCreate(pages);
    if (zs.err != .ok) {
        why = "no memory to send the zone";
        return;
    }
    // A cap sent is copied: ours goes when the console has its own.
    defer _ = usys.capDrop(zs.data[0]);
    const zm = usys.shmMap(zs.data[0]);
    if (zm.err != .ok) {
        why = "no memory to send the zone";
        return;
    }
    const page: [*]u8 = @ptrFromInt(zm.data[0]);
    std.mem.writeInt(u16, page[0..2], @intCast(zone.name.len), .little);
    @memcpy(page[2 .. 2 + zone.name.len], zone.name);
    std.mem.writeInt(u32, page[2 + zone.name.len ..][0..4], @intCast(zone.data.len), .little);
    @memcpy(page[2 + zone.name.len + 4 ..][0..zone.data.len], zone.data);
    _ = usys.shmUnmap(zm.data[0]);
    // The page goes with the message: the console maps it, copies, lets go.
    switch (usys.callTyped(shared.ConsReq, shared.ConsResp, cons_chan, .{ .zone = .{ .len = need } }, zs.data[0])) {
        .ok => |rep| switch (rep) {
            .ok => {
                var b: [128]u8 = undefined;
                _ = usys.log(glog, std.fmt.bufPrint(&b, "msh: the console's log times are {s} (the system default)", .{name}) catch "msh: the console's log times are the system default");
            },
            else => why = "the console refused the zone",
        },
        .err => why = "the console did not answer",
    }
}
const wifi_file = "wifi.msh";

fn wifiFileRead(out: []u8) ?[]const u8 {
    switch (fsc.fsOpen(conf_chan, conf_buf, wifi_file, 0)) {
        .fd => |fd| fsc.fsClose(conf_chan, fd),
        .err => |e| return if (e == .not_found) "" else null,
    }
    defer std.crypto.secureZero(u8, conf_buf[0..out.len]);
    return fsc.readWhole(conf_chan, conf_buf, wifi_file, out);
}

fn wifiFileWrite(text: []const u8) bool {
    const fd = switch (fsc.fsOpen(conf_chan, conf_buf, wifi_file, 1)) {
        .fd => |fd| fd,
        .err => return false,
    };
    defer fsc.fsClose(conf_chan, fd);
    defer std.crypto.secureZero(u8, conf_buf[0..text.len]);
    if (!fsc.fsTruncate(conf_chan, fd, 0) or !fsc.fsWriteAt(conf_chan, conf_buf, fd, 0, text)) return false;
    return fsc.fsSync(conf_chan);
}

/// `note`: a line on the console, now.
fn tellConsole(line: []const u8) void {
    printText(line);
    tty.out("\r\n");
}

/// A download's progress: one line, written over itself until the last.
fn progressConsole(line: []const u8, last: bool) void {
    tty.out("\r");
    tty.out(line);
    tty.out("\x1b[K");
    if (last) tty.out("\r\n");
}

fn consRead(max: u64) u64 {
    switch (usys.callTyped(shared.ConsReq, shared.ConsResp, cons_chan, .{
        .read = .{ .max = max },
    }, 0)) {
        .ok => |rep| switch (rep) {
            .n => |x| return x.n,
            else => usys.exit(144),
        },
        .err => usys.exit(145),
    }
}

const command_names = [_][]const u8{
    "ls",    "tree",    "cat",    "open",         "write",    "save",   "stat",
    "mkdir", "rm",      "mv",     "ln",           "readlink", "sync",   "df",
    "ps",    "mem",     "svc",    "start",        "stop",     "nodes",  "rspawn",
    "rand",  "run",     "help",   "exit",         "clear",    "source", "install",
    "share", "unshare", "shares", "accept-share", "bench",
} ++ acctcmds.command_names ++ calccmds.command_names ++ noticecmds.command_names;

/// The commands this shell runs: its own, and those of the families it
/// was built with (the library offers every command; a shell offers
/// what it can do).
fn shellHas(_: *const anyopaque, name: []const u8) bool {
    for (command_names) |c| if (is(c, name)) return true;
    return hostSignature(undefined, name) != null;
}

/// The program names on the stores this shell holds (`img/NAME.msh`),
/// for `run NAME` and `use NAME`: the user's own first.
fn storePrograms(out: []mosslib.complete.Program, names: []u8) []mosslib.complete.Program {
    var n: usize = 0;
    var used: usize = 0;
    for (stores, 0..) |maybe, si| {
        const st = maybe orelse continue;
        const len = fsc.fsList(st.chan, st.buf, "") orelse continue;
        var it = std.mem.splitScalar(u8, st.buf[0..@min(len, shared.fs_list_max)], '\n');
        while (it.next()) |entry| {
            if (!std.mem.endsWith(u8, entry, shared.img_manifest_ext)) continue;
            const name = entry[0 .. entry.len - shared.img_manifest_ext.len];
            if (name.len == 0 or n == out.len or used + name.len > names.len) continue;
            @memcpy(names[used .. used + name.len], name);
            out[n] = .{ .name = names[used .. used + name.len], .own = si == 0 };
            n += 1;
            used += name.len;
        }
    }
    return out[0..n];
}

/// Completion's scratch, reserved and committed as a completion grows
/// into it (most sessions never press Tab).
var complete_mem: [128 << 10]u8 align(4096) linksection(usys.reserved) = undefined;
var complete_bits: [mosslib.commit.Region.bitsFor(complete_mem.len)]u64 = undefined;
var complete_reg: ?mosslib.commit.Region = null;
var complete_src: [lineedit.max_line]u8 = undefined;
var program_list: [256]mosslib.complete.Program = undefined;
var program_names: [8 << 10]u8 = undefined;

/// Tab completion. Where a name is written — a command, `$name`, the
/// program after `run` or `use` — by the same library the Editor and
/// mshls complete with (lib/complete.zig), offering the commands this
/// shell has; paths elsewhere (listing the prefix's directory through
/// the view; directories get a trailing '/').
fn edComplete(_: *anyopaque, before: []const u8, word: []const u8, first: bool, out: *[lineedit.max_candidates][lineedit.candidate_len]u8, lens: *[lineedit.max_candidates]usize) usize {
    var n: usize = 0;
    // In command position a word with a `/` (or one starting `./`) is a
    // script's path: the library says `none` for it, and it is
    // completed as a path below.
    _ = first;
    if (before.len + word.len <= complete_src.len) {
        @memcpy(complete_src[0..before.len], before);
        @memcpy(complete_src[before.len .. before.len + word.len], word);
        const src = complete_src[0 .. before.len + word.len];
        if (complete_reg == null) complete_reg = usys.reservedRegion(&complete_mem, &complete_bits);
        var fba = mosslib.commit.Bump.init(&complete_reg.?, complete_mem.len);
        const C = mosslib.complete.For(mshl);
        const programs: []const mosslib.complete.Program = switch (C.contextAt(src, src.len).context) {
            .program => storePrograms(&program_list, &program_names),
            else => &.{},
        };
        // The session's own names (`def`s and `let`s typed on earlier
        // lines live in the interpreter, not in this line's text).
        var held: [mshl.max_vars]mshl.Interp.SessionName = undefined;
        var session: [mshl.max_vars]mosslib.complete.Session = undefined;
        const names = interp.sessionNames(&held);
        for (names, session[0..names.len]) |h, *o| o.* = .{ .name = h.name, .function = h.function };
        if (C.complete(fba.allocator(), src, src.len, .{ .programs = programs, .session = session[0..names.len], .filter = .{ .ctx = undefined, .has = shellHas } })) |r| switch (r.context) {
            .command, .variable, .program => {
                // The line editor replaces its whole word (split at
                // spaces): what of it is before the library's word (a
                // `(`, a `$`) stays in front of each candidate.
                const lead = src[before.len..@max(r.start, before.len)];
                for (r.items) |c| n = addCandidate(out, lens, n, c.label, "", lead, false);
                return n;
            },
            .none, .argument, .field, .key, .value => {},
        } else |_| {}
    }
    var slash: ?usize = null;
    for (word, 0..) |c, i| {
        if (c == '/') slash = i;
    }
    var dir = if (slash) |i| word[0..i] else "";
    const prefix = if (slash) |i| word[i + 1 ..] else word;
    const dir_prefix = if (slash) |i| word[0 .. i + 1] else "";
    // `./` is where the view starts: list it as "".
    if (is(dir, ".")) dir = "";
    while (std.mem.startsWith(u8, dir, "./")) dir = dir[2..];
    const t = targetOf(dir) orelse return 0;
    const count = fsc.fsList(t.chan, t.buf, t.path) orelse return 0;
    var names: [4096]u8 = undefined;
    const k = @min(count, names.len);
    @memcpy(names[0..k], t.buf[0..k]);
    var it = std.mem.splitScalar(u8, names[0..k], '\n');
    while (it.next()) |name| {
        if (name.len == 0 or !startsWith(name, prefix)) continue;
        var full: [256]u8 = undefined;
        const fl = joinPath(&full, t.path, name);
        const st = fsc.fsStat(t.chan, t.buf, full[0..fl]);
        const is_dir = st != null and st.?.typ == @intFromEnum(shared.FsType.dir);
        n = addCandidate(out, lens, n, name, "", dir_prefix, is_dir);
        if (n == lineedit.max_candidates) break;
    }
    return n;
}

fn addCandidate(out: *[lineedit.max_candidates][lineedit.candidate_len]u8, lens: *[lineedit.max_candidates]usize, n: usize, name: []const u8, prefix: []const u8, dir_prefix: []const u8, is_dir: bool) usize {
    if (n == lineedit.max_candidates or !startsWith(name, prefix)) return n;
    const total = dir_prefix.len + name.len + @intFromBool(is_dir);
    if (total > lineedit.candidate_len) return n;
    @memcpy(out[n][0..dir_prefix.len], dir_prefix);
    @memcpy(out[n][dir_prefix.len .. dir_prefix.len + name.len], name);
    if (is_dir) out[n][total - 1] = '/';
    lens[n] = total;
    return n + 1;
}

// ------------------------------------------------------------- the host
//
// Every command: typed IPC in, a Value out. The language never sees text
// from another service. Every command has a signature (checked by the
// interpreter around the call), and what the world decides — a program
// that is not there, a service that refuses — is a result whose err is
// a word; the shell's own words are below.

const shellsigs = @import("shellsigs.zig");
const Proc = shellsigs.Proc;
const Mem = shellsigs.Mem;
const Svc = shellsigs.Svc;
const Node = shellsigs.Node;

fn hostSignature(_: *anyopaque, name: []const u8) ?mshl.Signature {
    if (workcmds.signature(name)) |sig| return sig;
    if (fscmds.signature(name)) |sig| return sig;
    if (net != null) {
        if (tlscmds.signature(name)) |sig| return sig;
        if (netcmds.signature(name)) |sig| return sig;
        if (httpcmds.signature(name)) |sig| return sig;
    }
    if (fab_chan != 0) {
        if (fabcmds.signature(name)) |sig| return sig;
    }
    if (webcmds.signature(name)) |sig| return sig;
    if (calccmds.signature(name)) |sig| return sig;
    if (noticecmds.signature(name)) |sig| return sig;
    if (syscmds.signature(name)) |sig| return sig;
    return shellsigs.signature(name);
}

fn okv(it: *mshl.Interp, v: Value) mshl.Error!Value {
    return it.mkResult(true, v);
}

fn errWord(it: *mshl.Interp, word: []const u8) mshl.Error!Value {
    return it.mkResult(false, .{ .str = word });
}

fn hostCall(_: *anyopaque, it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!?Value {
    const a = it.arena;
    if (is(name, "help")) return try help(it, if (args.len > 0 and args[0] == .str) args[0].str else "");
    if (is(name, "exit")) return error.Exit;
    if (is(name, "clear")) {
        tty.out("\x1b[2J\x1b[H"); // clear the screen, cursor home (ctrl-l does the same)
        return .nothing;
    }
    if (is(name, "limits")) {
        // This shell's bounds on one line, and a change to them: a
        // record of the ones to change, `null` for none.
        if (args.len > 0) {
            const change = args[0].record;
            for (change.keys, change.vals) |k, v| {
                if (v != .int and v != .nothing) return it.fail("limits: {s} is a {s}; a limit is a number, or null for none", .{ k, v.typeName() });
                if (v == .int and v.int < 1) return it.fail("limits: {s} is {d}; a limit is 1 or more, or null for none", .{ k, v.int });
                if (is(k, "loop_turns")) {
                    it.limits.loop_turns = if (v == .int) @intCast(v.int) else null;
                } else if (is(k, "list_items")) {
                    if (v != .int) return it.fail("limits: list_items cannot be none: a list made whole is made in this line's memory", .{});
                    it.limits.list_items = @intCast(v.int);
                } else return it.fail("limits: no limit called {s} (loop_turns, list_items)", .{k});
            }
        }
        const keys = try a.dupe([]const u8, &.{ "loop_turns", "list_items" });
        const vals = try a.dupe(Value, &.{
            if (it.limits.loop_turns) |n| Value{ .int = @intCast(n) } else Value.nothing,
            .{ .int = @intCast(it.limits.list_items) },
        });
        return .{ .record = .{ .keys = keys, .vals = vals } };
    }
    if (try workcmds.call(it, name, args, input)) |v| return v;
    if (try fscmds.call(&fs_ctx, it, name, args, input)) |v| return v;
    if (net) |*nt| {
        // tls first: it answers for the socket commands on its own handles.
        if (try tlscmds.call(nt, it, name, args, input)) |v| return v;
        if (try netcmds.call(nt, it, name, args, input)) |v| return v;
        if (try httpcmds.call(nt, it, name, args, input)) |v| return v;
    }
    if (fab_chan != 0) {
        if (try fabcmds.call(&fab_ctx, it, name, args, input)) |v| return v;
    }
    if (try webcmds.call(it, name, args, input)) |v| return v;
    if (try calccmds.call(it, name, args, input)) |v| return v;
    if (try noticecmds.call(it, name, args, input)) |v| return v;
    if (try syscmds.call(it, name, args)) |v| return v;
    if (is(name, "ps")) return try psTable(it);
    if (is(name, "mem")) {
        const r = usys.sysInfo(spawner_h);
        if (r.err != .ok) return it.fail("mem: introspection denied", .{});
        return try mshl.toValue(a, Mem{ .free_mb = @intCast(r.data[0] >> 20), .total_mb = @intCast(r.data[1] >> 20), .cores = @intCast(r.data[2]), .uptime_s = @intCast(r.data[3] * usys.tick_ms / 1000) });
    }
    if (is(name, "svc")) return try svcTable(it);
    if (is(name, "start") or is(name, "stop")) {
        if (args[0] != .str) return it.fail("{s}: a service name expected, got a {s}", .{ name, args[0].typeName() });
        if (args[0].str.len == 0 or args[0].str.len > 16) return it.fail("{s}: a service name is 1..16 bytes", .{name});
        return try svcControl(it, name, args[0].str);
    }
    if (is(name, "nodes")) return try nodesTable(it);
    if (is(name, "rspawn")) {
        if (fab_chan == 0) return it.fail("rspawn: no fabric in this session", .{});
        if (args[0].int < 0 or args[1].int < 0) return it.fail("rspawn: node and image are not negative", .{});
        return try rspawn(it, @intCast(args[0].int), @intCast(args[1].int));
    }
    if (is(name, "rand")) {
        var bytes: [16]u8 = undefined;
        const e = usys.getrandom(&bytes);
        if (e == .bad_state) return it.fail("rand: kernel pool unseeded (no rngd)", .{});
        if (e != .ok) return it.fail("rand: refused", .{});
        var hex: [32]u8 = undefined;
        const digits = "0123456789abcdef";
        for (bytes, 0..) |x, i| {
            hex[i * 2] = digits[x >> 4];
            hex[i * 2 + 1] = digits[x & 15];
        }
        return .{ .str = try a.dupe(u8, &hex) };
    }
    if (is(name, "run")) return try cmdRun(it, args[0].str, if (args.len > 1) args[1].str else "", if (args.len > 2) args[2..] else &.{});
    if (is(name, "bench")) return try cmdBench(it, args);
    if (is(name, "install")) return try cmdInstall(it, args[0].str);
    if (is(name, "share")) return try cmdShare(it, args[0].str, args[1].str, args[2].str, args.len > 3);
    if (is(name, "unshare")) return try cmdUnshare(it, args[0].str);
    if (try acctcmds.call(it, name, args)) |v| return v;
    if (is(name, "shares")) return try cmdShares(it);
    if (is(name, "accept-share")) return try cmdAccept(it, args[0].str);
    if (isScriptPath(name)) return try runScriptPath(it, name, args);
    return null;
}

/// A command name that is not a command but a path to a script: it holds
/// a `/` (`data/test.msh`, `./x.msh`) or ends in `.msh`. The language
/// reads such a word as a name like any other; only here, when nothing
/// else answered to it, is it taken for a file.
pub fn isScriptPath(name: []const u8) bool {
    return std.mem.indexOfScalar(u8, name, '/') != null or std.mem.endsWith(u8, name, ".msh");
}

/// `PATH ARGS…` typed as a command: the script at PATH in this shell's
/// view, run as its own program — `run mshrun PATH ARGS…`, its own domain
/// and budget, `$args` the words after it. (`source PATH` is the other
/// way: in this shell, its definitions kept.)
fn runScriptPath(it: *mshl.Interp, name: []const u8, args: []const Value) mshl.Error!Value {
    var path = name;
    while (std.mem.startsWith(u8, path, "./")) path = path[2..];
    while (path.len > 0 and path[0] == '/') path = path[1..];
    if (path.len > 0 and path[0] == '@') return it.fail("{s}: a script is run from your own files; copy it from the share first", .{name});
    const t = try target(it, path);
    const st = fsc.fsStat(t.chan, t.buf, t.path) orelse return it.fail("{s}: no such script in your files (a command name with a / or ending in .msh is a script's path)", .{name});
    if (st.typ == @intFromEnum(shared.FsType.dir)) return it.fail("{s}: a directory, not a script", .{name});
    const words = try it.arena.alloc(Value, args.len);
    for (args, words) |a, *w| w.* = .{ .str = switch (a) {
        .str => |x| x,
        .int => |x| try std.fmt.allocPrint(it.arena, "{d}", .{x}),
        .float => |x| try std.fmt.allocPrint(it.arena, "{d}", .{x}),
        .bool => |x| if (x) "true" else "false",
        else => return it.fail("{s}: a script is handed words; this argument is a {s}", .{ name, a.typeName() }),
    } };
    return try cmdRun(it, "mshrun", path, words);
}

/// `help`: the commands, and the documentation's pages by name.
/// `help TOPIC`: that page (docs/TOPIC.md, the source the site is built
/// from), as text for this terminal. The pages come through a view of
/// their own, read-only: a shell without it has the commands' list and
/// says the rest is not here.
fn help(it: *mshl.Interp, topic: []const u8) mshl.Error!Value {
    const a = it.arena;
    var out: std.ArrayList(u8) = .empty;
    if (topic.len == 0) {
        try out.appendSlice(a, help_text);
        if (docs_chan == 0) return .{ .str = out.items };
        try out.appendSlice(a, "\n\nthe documentation, a page at a time (help TOPIC):\n ");
        const n = fsc.fsList(docs_chan, docs_buf, "") orelse 0;
        var names: std.ArrayList([]const u8) = .empty;
        var list = std.mem.tokenizeScalar(u8, try a.dupe(u8, docs_buf[0..@intCast(n)]), '\n');
        while (list.next()) |name| {
            if (std.mem.endsWith(u8, name, ".md") and !std.mem.eql(u8, name, "README.md")) try names.append(a, name[0 .. name.len - 3]);
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn before(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.before);
        for (names.items) |name| {
            try out.append(a, ' ');
            try out.appendSlice(a, name);
        }
        try out.appendSlice(a, "\n  help NAME              a command's own page: help ls, help where, help fetch" ++
            "\n  help commands          every command, by what it is for" ++
            "\n  help getting-started   from nothing to a desktop; help desktop, help updating, help wireless" ++
            "\n  help msh               the language" ++
            "\n  help docs              every page, and what each covers");
        return .{ .str = out.items };
    }
    if (docs_chan == 0) return it.fail("help: this shell was not given the documentation", .{});
    for (topic) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return it.fail("help: a topic is a page's name; `help` lists them", .{});
    }
    // A command's page first (`help ls`), then a page of the guide
    // (`help msh`): no two share a name. `help commands` is the list of
    // every command; `help docs` the list of every page.
    const candidates = [_][]const u8{
        if (is(topic, "commands")) "commands/README.md" else try std.fmt.allocPrint(a, "commands/{s}.md", .{topic}),
        if (is(topic, "docs")) "README.md" else try std.fmt.allocPrint(a, "{s}.md", .{topic}),
    };
    const src = for (candidates) |path| {
        switch (try fscmds.readFileViaR(it, docs_chan, docs_buf, path)) {
            .text => |t| break t,
            .err => {},
        }
    } else return it.fail("help: no command or page called {s}; `help commands` and `help docs` list them", .{topic});
    try @import("mosslib").markdown.toText(a, &out, src, .{ .page_ext = "", .width = 78 });
    return .{ .str = std.mem.trimEnd(u8, out.items, "\n") };
}

var docs_chan: u64 = 0;
var docs_buf: [*]u8 = undefined;

const help_text =
    \\commands (every one yields a value; pipe them):
    \\  ls [p] | tree [p] [--depth n] | stat p | cat p | write p text | save p
    \\  mkdir p | rm p | mv a b | ln p target | readlink p | df | sync
    \\  ps | mem | svc | start N | stop N | nodes | rspawn N I | rand
    \\  run NAME [path] [w..]  a program from your store (img/) or the system's, in its own domain; its result is a value
    \\  dir/s.msh [w..]       a script of yours run as a program (run mshrun dir/s.msh w..; $args is [w..])
    \\  install NAME           copy a program (or a module) from the system store into your own (img/)
    \\  share PATH NAME USER [rw]  offer a view of PATH in your home to USER as NAME
    \\  unshare NAME | shares  withdraw an offer (holders lose it) | list offers to and by you
    \\  accept-share NAME      mount an offer made to you: paths @NAME/...
    \\  source p               run a script in this session (startup: conf/msh/startup.msh)
    \\  x | to-data | save p   write a value as data; open p | from-data reads it back
    \\  def name [a b] { .. }  a function ($in is the pipeline input); fn [a] { .. } is a value; $f args calls one
    \\  use p | use NAME       a file (or a module from the store) evaluated as a module: a record of its bindings
    \\  connect ADDR PORT | listen PORT | accept-connection $l | send $s DATA | recv $s | close $s | status $s
    \\                         sockets as values (results: ok/err), when this shell holds a network view
    \\  http-read $s | http-write $s RESP | serve $l $handler [n] | fetch URL [{ method, headers, body }]
    \\                         HTTP on those sockets; a handler returns a record { status, headers, body }, text, or data (JSON)
    \\  x | remote NODE { .. }  run the block on another node with $in = x (the fabric)
    \\  sleep MS | now | date  wait; milliseconds since boot (a clock for measuring); the wall clock as a record
    \\language:
    \\  x | where size > 4kb | sort-by name --desc | select name size
    \\  x | get col | first n | last n | reverse | len | keys | lines
    \\  x | map { $it * 2 } | filter { .. } | reduce 0 { $acc + $it } | any | all | find
    \\  let v = expr; $v; "text ${v}"; if c { } else { }; for x in list { }
    \\  while c { }; (sub | pipeline); [a, b]; { k: v }; x > path  (save rendered)
    \\  ok v | err e; r?; try { cmd }; match v { ok $x => ..; err $e => ..; [$h, ..$t] => ..; _ => .. }
    \\  what the world decides is a result: cat p? | lines; match (cat p) { ok $t => ..; err not_found => .. }
    \\  str v | int text | float text | type v | to-bytes | from-bytes   (strong types: nothing coerces)
    \\  let x: { name: string } = ..; def f [n: int] -> int { .. }; match v: dir | file { .. }   (shapes, checked where they run)
    \\  x | check $Shape; shape { k: int }; signature CMD   (a shape is a value; every command declares one)
    \\  ctrl-a/e, arrows, ctrl/alt-left/right and alt-b/f by words; ctrl-w, alt-backspace,
    \\  alt-d cut a word; ctrl-u/k to the start/end; ctrl-y puts it back; tab completes
    \\  history is kept between sessions (state/msh.history; a line that
    \\  begins with a space is not); ctrl-r searches it as you type
    \\  clear (or ctrl-l) | help | exit
;

// ---------------------------------------------------------- introspection

fn psTable(it: *mshl.Interp) mshl.Error!Value {
    const a = it.arena;
    // Room for a machine's every domain: it was sixteen, and the
    // seventeenth (the notice hub, on the Pi's profile) pushed the last
    // one silently off the table.
    var recs: [128 * shared.DomainRec.size]u8 = undefined;
    const r = usys.domainList(spawner_h, &recs);
    if (r.err != .ok) return it.fail("ps: introspection denied", .{});
    var rows: std.ArrayList(Proc) = .empty;
    for (0..r.data[0]) |i| {
        const rec = shared.DomainRec.decode(recs[i * shared.DomainRec.size ..][0..shared.DomainRec.size]);
        try rows.append(a, .{
            .id = rec.id,
            .name = try a.dupe(u8, rec.nameSlice()),
            .state = switch (rec.state) {
                .alive => .alive,
                .dying => .dying,
                .dead => .dead,
            },
            .threads = rec.threads,
            .kobj_kb = @intCast(rec.kobj_kb >> 32),
            .kobj_max = @intCast(rec.kobj_kb & 0xffff_ffff),
            .user_kb = @intCast(rec.user_kb >> 32),
            .user_max = @intCast(rec.user_kb & 0xffff_ffff),
        });
    }
    if (rows.items.len == 0) return .{ .table = .{ .cols = &.{ "id", "name", "state", "threads", "kobj_kb", "kobj_max", "user_kb", "user_max" }, .rows = &.{} } };
    return try mshl.toValue(a, @as([]const Proc, rows.items));
}

fn svcTable(it: *mshl.Interp) mshl.Error!Value {
    const a = it.arena;
    // init fills a buffer with a UnitRec per unit it knows; svc is the
    // table (filter it with `where`). No fixed catalog of service ids.
    const sh = usys.shmCreate(4); // 256 records: every unit init can hold
    if (sh.err != .ok) return it.fail("svc: out of shared memory", .{});
    defer _ = usys.capDrop(sh.data[0]);
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return it.fail("svc: cannot map the buffer", .{});
    defer _ = usys.shmUnmap(m.data[0]);
    const buf: [*]u8 = @ptrFromInt(m.data[0]);
    const n = switch (usys.callTyped(shared.InitRequest, shared.InitReply, init_chan, .list, sh.data[0])) {
        .ok => |rep| switch (rep) {
            .listed => |l| l.n,
            else => return it.fail("svc: bad reply from init", .{}),
        },
        .err => return it.fail("svc: init unreachable", .{}),
    };
    var rows: std.ArrayList(Svc) = .empty;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const rec = shared.UnitRec.decode(buf[i * shared.UnitRec.size ..][0..shared.UnitRec.size]);
        var nlen: usize = 0;
        while (nlen < 16 and rec.name[nlen] != 0) nlen += 1;
        try rows.append(a, .{
            .name = try a.dupe(u8, rec.name[0..nlen]),
            .state = if (rec.up != 0) .up else .down,
            .restarts = @intCast(rec.restarts),
            .max = @intCast(rec.max_restarts),
        });
    }
    return try mshl.toValue(a, @as([]const Svc, rows.items));
}

/// `start N` / `stop N`: what init decides is a result.
fn svcControl(it: *mshl.Interp, op: []const u8, name: []const u8) mshl.Error!Value {
    const w = shared.strToWords(name);
    if (is(op, "start")) {
        switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, init_chan, .{
            .connect_named = .{ .a = w[0], .b = w[1] },
        }, 0)) {
            .ok => |ok| switch (ok.rep) {
                .connected => {
                    if (ok.cap != 0) _ = usys.capDrop(ok.cap); // we only wanted the side effect
                    return try okv(it, .{ .str = "started" });
                },
                else => return try errWord(it, "refused"),
            },
            .err => return try errWord(it, "unreachable"),
        }
    }
    switch (usys.callTyped(shared.InitRequest, shared.InitReply, init_chan, .{
        .stop_named = .{ .a = w[0], .b = w[1] },
    }, 0)) {
        .ok => |rep| switch (rep) {
            .stopped => return try okv(it, .{ .str = "stopped" }),
            else => return try errWord(it, "refused"),
        },
        .err => return try errWord(it, "unreachable"),
    }
}

// ----------------------------------------------------------------- fabric

fn fabAttach() bool {
    if (fab_buf != 0) return true;
    if (fab_chan == 0) return false;
    const s = usys.shmCreate(1);
    if (s.err != .ok) return false;
    const m = usys.shmMap(s.data[0]);
    if (m.err != .ok) return false;
    switch (usys.callTyped(shared.FabReq, shared.FabResp, fab_chan, .attach_buf, s.data[0])) {
        .ok => {},
        .err => return false,
    }
    fab_buf = m.data[0];
    return true;
}

fn nodesTable(it: *mshl.Interp) mshl.Error!Value {
    const a = it.arena;
    if (!fabAttach()) return it.fail("nodes: fabric unreachable", .{});
    const n = switch (usys.callTyped(shared.FabReq, shared.FabResp, fab_chan, .members, 0)) {
        .ok => |rep| switch (rep) {
            .num => |x| x.n,
            else => return it.fail("nodes: bad reply", .{}),
        },
        .err => return it.fail("nodes: fabric unreachable", .{}),
    };
    var rows: std.ArrayList(Node) = .empty;
    const recs: [*]const u8 = @ptrFromInt(fab_buf);
    for (0..n) |i| {
        const rec = recs[i * shared.fab_member_size ..];
        try rows.append(a, .{
            .id = @as(i64, rec[0]) | (@as(i64, rec[1]) << 8),
            .state = if (rec[2] != 0) .up else .down,
            .free_mb = @as(i64, rec[4]) | (@as(i64, rec[5]) << 8),
        });
    }
    if (rows.items.len == 0) return .{ .table = .{ .cols = &.{ "id", "state", "free_mb" }, .rows = &.{} } };
    return try mshl.toValue(a, @as([]const Node, rows.items));
}

fn rspawn(it: *mshl.Interp, node: u64, image: u64) mshl.Error!Value {
    switch (usys.callTypedCap(shared.FabReq, shared.FabResp, fab_chan, .{
        .remote_spawn = .{ .node = node, .image = image, .arg = 2 },
    }, 0)) {
        .ok => |ok| switch (ok.rep) {
            .spawned => |sp| {
                if (ok.cap == 0) return try errWord(it, "error");
                defer _ = usys.capDrop(ok.cap);
                // Prove the remote channel with a typed RPC through it.
                const r = usys.callRaw(ok.cap, shared.encodeMsg(shared.CalcRequest, .{
                    .add = .{ .a = 40, .b = 2 },
                }), 0);
                var sum: i64 = -1;
                if (r.err == .ok and r.data[0] != shared.fabric_err_sentinel) {
                    if (shared.decodeMsg(shared.CalcReply, r.data)) |crep| {
                        if (crep == .sum) sum = @intCast(crep.sum.value);
                    }
                }
                return try okv(it, try record(it, &.{ "node", "rpc_40_plus_2" }, &.{ .{ .int = @intCast(sp.node) }, .{ .int = sum } }));
            },
            .fab_err => |e| return try errWord(it, fabcmds.fabErrName(e.code)),
            else => return try errWord(it, "error"),
        },
        .err => return it.fail("rspawn: fabric unreachable", .{}),
    }
}

// -------------------------------------------------------------------- run
//
// `run NAME [path]`: a program from the content-addressed img/ store gets
// its own domain with exactly what its unit file (boot/conf/units/NAME.msh)
// says — kernel grants, and a view of the argument path for a tool that
// takes one — plus the console, then msh waits for it to exit. The image
// is read through msh's view, verified against its digest, and spawned
// from msh's stage.

// ------------------------------------------------------------- sharing
//
// A share is a view of a path in this home, derived here (a badged cap
// on the home filesystem, with the badge learned from the reply) and
// handed to the session manager with a name and a user. The other
// user's shell lists offers, accepts one — the cap comes back to it —
// and mounts it as `@NAME`. `unshare` asks the home filesystem, through
// the manager, to withdraw the view: the holder's calls fail from then
// on, whatever copies of the cap exist.

fn sessWord(off: usize, s: []const u8) u64 {
    @memcpy(sess_buf[off .. off + s.len], s);
    return @as(u64, off) | (@as(u64, s.len) << 32);
}

/// The manager's answer as a word: what it decided, for a script to
/// match on.
fn sessWordOf(resp: shared.SessResp) []const u8 {
    return switch (resp) {
        .sess_err => |e| switch (e.code) {
            2 => "not_found",
            4 => "refused",
            5 => "denied",
            6 => "no_such_user",
            7, 8 => "exists",
            9 => "home_elsewhere",
            else => "refused",
        },
        .denied => "denied",
        else => "refused",
    };
}

fn cmdShare(it: *mshl.Interp, path: []const u8, name: []const u8, user: []const u8, rw: bool) mshl.Error!Value {
    if (sess_chan == 0) return try errWord(it, "no_session");
    if (path.len > 0 and path[0] == '@') return it.fail("share: only paths in your own home can be shared", .{});
    if (name.len == 0 or name.len > 16 or user.len == 0 or user.len > 16) return it.fail("share: NAME and USER are at most 16 characters", .{});
    if (path.len > 64) return it.fail("share: PATH is at most 64 characters", .{});
    const d = fsc.fsDeriveBadged(fs_chan, fs_buf, path, !rw) orelse return try errWord(it, "not_found");
    const nw = sessWord(0, name);
    _ = sessWord(64, user);
    _ = sessWord(128, path);
    const user_path: u64 = 64 | (@as(u64, user.len) << 16) | (@as(u64, 128) << 32) | (@as(u64, path.len) << 48);
    const badge_rw: u64 = d.badge | (@as(u64, @intFromBool(rw)) << 63);
    const res = usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .{ .share = .{ .name = nw, .user_path = user_path, .badge = badge_rw } }, d.cap);
    _ = usys.capDrop(d.cap); // the manager's copy (or nobody's) carries on
    switch (res) {
        .ok => |rep| if (rep != .ok) return try errWord(it, sessWordOf(rep)),
        .err => |e| return it.fail("share: {t}", .{e}),
    }
    return try okv(it, .nothing);
}

fn cmdUnshare(it: *mshl.Interp, name: []const u8) mshl.Error!Value {
    if (sess_chan == 0) return try errWord(it, "no_session");
    if (name.len == 0 or name.len > 16) return it.fail("unshare: NAME is at most 16 characters", .{});
    switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .{ .unshare = .{ .name = sessWord(0, name) } }, 0)) {
        .ok => |rep| if (rep != .ok) return try errWord(it, sessWordOf(rep)),
        .err => |e| return it.fail("unshare: {t}", .{e}),
    }
    return try okv(it, .nothing);
}

fn cmdShares(it: *mshl.Interp) mshl.Error!Value {
    if (sess_chan == 0) return it.fail("shares: no session manager here", .{});
    switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .shares, 0)) {
        .ok => |rep| switch (rep) {
            .data => |d| {
                const text = try it.arena.dupe(u8, sess_buf[0..@min(d.len, 4096)]);
                const v = try mshl.tableize(it.arena, try it.parseData(text));
                // No offers: an empty table, still a table.
                if (v == .list and v.list.len == 0) return .{ .table = .{ .cols = &.{ "name", "path", "from", "to", "rw", "accepted" }, .rows = &.{} } };
                return v;
            },
            else => return it.fail("shares: {s}", .{sessWordOf(rep)}),
        },
        .err => |e| return it.fail("shares: {t}", .{e}),
    }
}

fn cmdAccept(it: *mshl.Interp, name: []const u8) mshl.Error!Value {
    if (sess_chan == 0) return try errWord(it, "no_session");
    if (name.len == 0 or name.len > 16) return it.fail("accept-share: NAME is at most 16 characters", .{});
    // A mount by that name, dead or alive, goes first: its cap is dropped
    // (the owner's filesystem hears of it); its buffer stays mapped.
    var slot: ?*Mount = null;
    for (&mounts) |*m| {
        if (m.used and is(m.name[0..m.len], name)) {
            _ = usys.capDrop(m.chan);
            m.used = false;
        }
        if (!m.used and slot == null) slot = m;
    }
    const m = slot orelse return try errWord(it, "no_room");
    switch (usys.callTypedCap(shared.SessReq, shared.SessResp, sess_chan, .{ .accept = .{ .name = sessWord(0, name) } }, 0)) {
        .ok => |ok| {
            if (ok.rep != .ok) return try errWord(it, sessWordOf(ok.rep));
            if (ok.cap == 0) return it.fail("accept-share: the manager sent no view", .{});
            m.* = .{ .used = true, .len = name.len, .chan = ok.cap, .buf = @ptrFromInt(fsc.attachBuf(ok.cap).va) };
            @memcpy(m.name[0..name.len], name);
        },
        .err => |e| return it.fail("accept-share: {t}", .{e}),
    }
    return try okv(it, .nothing);
}

/// `img/<name>.msh` in the user's own store, then the system's.
/// Load the mshrun image into the run stage for a `spawn` worker, and
/// return its stage handle verified — or null if the store cannot give
/// it. `spawn` runs a worker, which is mshrun in its serving mode.
fn loadWorkerStage(it: *mshl.Interp) ?u64 {
    return progload.loadImage(it, "mshrun", &stores, &run_stage);
}

/// `run NAME [path]`: what the store and the spawner decide is a result
/// (`err not_found`, `err bad_digest` …); the program's own value is the
/// `ok`.
fn cmdRun(it: *mshl.Interp, name: []const u8, path: []const u8, words: []const Value) mshl.Error!Value {
    // The path and the words after it, NUL-separated, as the program is
    // handed them: all of it or none — never cut short.
    var arg_text: std.ArrayList(u8) = .empty;
    try arg_text.appendSlice(it.arena, path);
    for (words) |w| {
        if (std.mem.indexOfScalar(u8, w.str, 0) != null) return it.fail("run: an argument cannot hold a NUL byte", .{});
        try arg_text.append(it.arena, 0);
        try arg_text.appendSlice(it.arena, w.str);
    }
    if (arg_text.items.len > boot.max_arg) return it.fail("run: the path and arguments are {d} bytes; a program is handed at most {d}", .{ arg_text.items.len, boot.max_arg });
    const prog = (try progload.find(it, name, &stores)) orelse {
        notInStores(name);
        return try runRefused(it, name, "not_found");
    };
    const len = progload.stageInto(&prog, &run_stage) orelse return try runRefused(it, name, "unreadable");
    if (!run_stage.verify(len, &prog.digest)) return try runRefused(it, name, "bad_digest");

    // The manifest says what the program is handed: kernel grants and
    // views (a view path of `arg` is the run argument), and the system
    // store when it asks (`{ tag: store }`). The console is always ours
    // to give.
    var flags: u64 = shared.SpawnFlags.grant_log | shared.SpawnFlags.chan_side_a;
    var run_arg: u64 = 0;
    var budget_user_kb: u64 = 0;
    var budget_kobj_kb: u64 = 1 << 10;
    var give_store = false;
    // The fs views the manifest asks for, each under its own tag (a
    // give without one is `view`, the common case): apply asks for both
    // its conf view and the home tier, so one `view` slot is not enough.
    var derived: [4]struct { tag: shared.CapTag, cap: u64 } = undefined;
    var nderived: usize = 0;
    errdefer for (derived[0..nderived]) |d| {
        _ = usys.capDrop(d.cap);
    };
    {
        const unit = prog.manifest;
        if (unit.record.get("grant")) |g| {
            if (g == .list) for (g.list) |item| {
                if (item == .str and is(item.str, "spawner")) flags |= shared.SpawnFlags.grant_spawner;
                if (item == .str and is(item.str, "introspect")) flags |= shared.SpawnFlags.grant_introspect;
                if (item == .str and is(item.str, "bootfs")) flags |= shared.SpawnFlags.grant_bootfs;
            };
        }
        if (unit.record.get("arg")) |g| {
            if (g == .int) run_arg = @intCast(@max(g.int, 0));
        }
        // A manifest may say what memory its program needs (`budget: {
        // user, kobj }`): lent from this shell's own, which the kernel
        // holds it within (a child's account is charged up to ours).
        if (unit.record.get("budget")) |b| if (b == .record) {
            if (b.record.get("user")) |u| if (u == .int and u.int > 0) {
                budget_user_kb = @intCast(@divTrunc(u.int, 1024));
            };
            if (b.record.get("kobj")) |k| if (k == .int and k.int > 0) {
                budget_kobj_kb = @intCast(@divTrunc(k.int, 1024));
            };
        };
        if (unit.record.get("give")) |g| {
            if (g == .list) for (g.list) |item| {
                if (item != .record) continue;
                var cap_tag: shared.CapTag = .view;
                if (item.record.get("tag")) |tg| {
                    if (tg == .str and is(tg.str, "store")) {
                        give_store = true;
                        continue;
                    }
                    if (tg == .str) cap_tag = std.meta.stringToEnum(shared.CapTag, tg.str) orelse .view;
                }
                const fs_path = item.record.get("fs") orelse continue;
                if (fs_path != .str) continue;
                const p = if (is(fs_path.str, "arg")) path else fs_path.str;
                var ro = true;
                if (item.record.get("ro")) |r| ro = r.asBool();
                const t = try target(it, p);
                const cap = fsc.fsDerive(t.chan, t.buf, t.path, ro) orelse return try errWord(it, "no_such_path");
                if (nderived == derived.len) {
                    _ = usys.capDrop(cap);
                    return it.fail("run: too many views to give", .{});
                }
                derived[nderived] = .{ .tag = cap_tag, .cap = cap };
                nderived += 1;
            };
        }
    }

    // The tool serves side A of its boot channel; we feed it caps on B.
    const ch = usys.chanCreate();
    if (ch.err != .ok) return it.fail("run: out of channels", .{});
    // Tools with spawners get a larger subtree budget. Plain tools still
    // need 12 MB for AMD64's mshrun image, stack and working allocations.
    // Actual allocations also charge the shell's own budget (64 MB in its unit files).
    const child_mb: u64 = if (budget_user_kb != 0) budget_user_kb else if (flags & shared.SpawnFlags.grant_spawner != 0) 24 << 10 else 12 << 10;
    // The last `run`'s child is reaped asynchronously and its memory is
    // charged until then: a refusal for room right after one is retried
    // for a moment before it is real (the webhost's lesson).
    var sp = usys.spawn(spawner_h, run_stage.handle, run_arg, ch.data[0], flags, usys.kbLimits(budget_kobj_kb, child_mb));
    var tries: usize = 0;
    while (sp.err == .no_space and tries < 50) : (tries += 1) {
        usys.sleepMs(20);
        sp = usys.spawn(spawner_h, run_stage.handle, run_arg, ch.data[0], flags, usys.kbLimits(budget_kobj_kb, child_mb));
    }
    if (tries > 0) {
        var note: [96]u8 = undefined;
        _ = usys.log(glog, std.fmt.bufPrint(&note, "run: room for {s} after {d} retries: {s}", .{ name, tries, @tagName(sp.err) }) catch "run: retried");
    }
    _ = usys.capDrop(ch.data[0]);
    if (sp.err != .ok) {
        _ = usys.capDrop(ch.data[1]);
        var why: [160]u8 = undefined;
        _ = usys.warn(glog, std.fmt.bufPrint(&why, "run: {s} refused ({s}) for {d} KB of memory; the kernel's log says which account", .{ name, @tagName(sp.err), child_mb }) catch "run: refused");
        return try errWord(it, "refused");
    }
    const bch = ch.data[1];
    // A clean result buffer: the program's value comes back through it.
    @memset(@as([*]u8, @ptrFromInt(run_out_va))[0 .. run_out_pages * 4096], 0);
    var ok = boot.giveCap(bch, .console, cons_chan) and boot.giveCap(bch, .console_buf, cons_shm_h) and boot.giveCap(bch, .out, run_out_h);
    for (derived[0..nderived]) |d| {
        if (ok) ok = boot.giveCap(bch, d.tag, d.cap);
        _ = usys.capDrop(d.cap);
    }
    nderived = 0;
    if (ok and give_store) {
        if (sys_store) |st| ok = boot.giveCap(bch, .store, st.chan);
    }
    // The argument is a path in this shell's view, named by whoever typed
    // it (a program reads it there, not in the boot archive).
    if (ok and arg_text.items.len > 0) ok = boot.giveArg(bch, arg_text.items, true);
    if (ok) ok = boot.give(bch, .go, 0);
    if (!ok) tty.out("run: the program did not take its setup\r\n");

    // The console is the tool's until it exits.
    while (true) {
        const st = usys.domainStat(sp.data[0]);
        if (st.err != .ok or st.data[0] == @intFromEnum(shared.DomainState.dead)) {
            if (st.err == .ok and st.data[1] != 0) {
                var l: tty.Line = .{};
                _ = l.str("run: ").str(name).str(" exited with code ").num(st.data[1]);
                l.flush();
            }
            break;
        }
        usys.sleep(1);
    }
    _ = usys.capDrop(sp.data[0]);
    _ = usys.capDrop(bch);
    // Whatever the program wrote back is its value; nothing = nothing.
    const out_bytes = @as([*]const u8, @ptrFromInt(run_out_va));
    var n: usize = 0;
    while (n < run_out_pages * 4096 and out_bytes[n] != 0) n += 1;
    if (n == 0) return try okv(it, .nothing);
    const text = try it.arena.dupe(u8, out_bytes[0..n]);
    return try okv(it, try mshl.tableize(it.arena, try it.parseData(text)));
}

/// `bench [GROUP...]`: the machine measured (docs/commands/bench.md).
/// `machine` and `pixels` are the `bench` program, run as `run bench`
/// runs it, handed this shell's figures for the cores and the memory
/// (it holds no introspection of its own); its lines go to this
/// console and the system log, and the whole result is kept in
/// `state/bench/VERSION-TIME.txt`. `script` is the same program under
/// a second manifest (`benchjs`: a spawner, and memory lent from this
/// shell's budget for the script domains), its lines on this console
/// too. `web` is not built.
fn cmdBench(it: *mshl.Interp, args: []const Value) mshl.Error!Value {
    var words: std.ArrayList(Value) = .empty;
    var tool = args.len == 0;
    var skip_to: usize = 0;
    for (args, 0..) |w, wi| {
        if (wi < skip_to) continue;
        if (is(w.str, "script")) {
            // The script group is the same program under a second
            // manifest (`benchjs`): a spawner for the script domains and
            // the memory they need, lent from this shell's. Its lines
            // come to this console as the others' do. The words after it
            // that name no group name its programs (`bench script
            // prop-mono json`); none runs them all.
            var only: std.ArrayList(Value) = .empty;
            for (args[wi + 1 ..]) |x| {
                if (is(x.str, "machine") or is(x.str, "pixels") or is(x.str, "web") or is(x.str, "script") or std.mem.startsWith(u8, x.str, "-")) break;
                try only.append(it.arena, x);
            }
            skip_to = wi + 1 + only.items.len;
            const r = try cmdRun(it, "benchjs", "", only.items);
            if (r == .result and !r.result.ok) {
                var l: tty.Line = .{};
                _ = l.str("bench: the script group could not run (run benchjs: ").str(if (r.result.val == .str) r.result.val.str else "refused").str(")");
                l.flush();
            }
            continue;
        }
        if (is(w.str, "web")) {
            tty.out("bench: the web group is not built yet (ROADMAP: it needs a page host with a page's budget)\r\n");
            continue;
        }
        tool = true;
        try words.append(it.arena, w);
    }
    if (!tool) return try okv(it, .nothing);
    const si = usys.sysInfo(spawner_h);
    if (si.err == .ok) {
        try words.append(it.arena, .{ .str = try std.fmt.allocPrint(it.arena, "--cores={d}", .{si.data[2]}) });
        try words.append(it.arena, .{ .str = try std.fmt.allocPrint(it.arena, "--ram={d}", .{si.data[1] >> 20}) });
    }
    const r = try cmdRun(it, "bench", "", words.items);
    if (r != .result or !r.result.ok or r.result.val != .record) return r;
    const rec = r.result.val.record;
    const start = rec.get("start") orelse return r;
    const done = rec.get("done") orelse return r;
    const results = rec.get("results") orelse return r;
    if (start != .str or done != .str or results != .table) return r;
    // The file: the lines as printed, under the build's version and the
    // time (`state/bench/2026.12.18.1200-c7469ba-2026-12-18T12-00-01.txt`).
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(it.arena, start.str);
    try text.append(it.arena, '\n');
    for (results.table.rows) |row| {
        if (row.len < 5 or row[4] != .str) continue;
        try text.appendSlice(it.arena, row[4].str);
        try text.append(it.arena, '\n');
    }
    try text.appendSlice(it.arena, done.str);
    try text.append(it.arena, '\n');
    var version: []const u8 = "dev";
    var toks = std.mem.tokenizeScalar(u8, start.str, ' ');
    _ = toks.next();
    _ = toks.next();
    if (toks.next()) |v| version = v;
    var when_b: [32]u8 = undefined;
    var when: []const u8 = "unknown-time";
    if (usys.wallMs()) |ms| {
        const iso = shared.civil.isoText(&when_b, @intCast(ms / 1000));
        for (when_b[0..iso.len]) |*c| if (c.* == ':') {
            c.* = '-';
        };
        when = when_b[0..iso.len -| 1];
    }
    const path = try std.fmt.allocPrint(it.arena, "state/bench/{s}-{s}.txt", .{ version, when });
    _ = try fscmds.call(&fs_ctx, it, "mkdir", &.{.{ .str = "state" }}, null);
    _ = try fscmds.call(&fs_ctx, it, "mkdir", &.{.{ .str = "state/bench" }}, null);
    const w = try fscmds.call(&fs_ctx, it, "write", &.{ .{ .str = path }, .{ .str = text.items } }, null);
    var l: tty.Line = .{};
    if (w) |wv| {
        if (wv == .result and wv.result.ok) {
            _ = l.str("bench: kept in ").str(path);
        } else _ = l.str("bench: could not keep the results in ").str(path);
    }
    l.flush();
    return r;
}

/// A program that could not be started: the word for the script, and a
/// line in the log for whoever reads the machine's (a refusal that says
/// nothing there cost a board's first `bench script` its diagnosis).
fn runRefused(it: *mshl.Interp, name: []const u8, word: []const u8) mshl.Error!Value {
    var l: [128]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&l, "run: {s}: {s}", .{ name, word }) catch "run: refused");
    return try errWord(it, word);
}

/// Why `run NAME` found nothing, for the person at the console: which
/// stores were looked in, and the one this shell was not given. The
/// result stays `err not_found` for a script to match on.
fn notInStores(name: []const u8) void {
    var l: tty.Line = .{};
    _ = l.str("run: no program called ").str(name).str(" in ");
    if (own_store != null and sys_store != null) {
        _ = l.str("your store (img/) or the system's");
    } else if (own_store != null) {
        _ = l.str("your store (img/); this shell was not given the system's (its unit has no `{ tag: store }`)");
    } else if (sys_store != null) {
        _ = l.str("the system's store");
    } else _ = l.str("any store: this shell was given none");
    l.flush();
}

/// `install NAME`: the program's image (or a module's source) and its
/// manifest, copied from the system store into the user's own — the
/// blob verified against its digest on the way, present ones skipped
/// (the name IS the content). From then on `run NAME` (or `use NAME`)
/// finds it in the user's store first. What the stores decide is a
/// result.
fn cmdInstall(it: *mshl.Interp, name: []const u8) mshl.Error!Value {
    const own = own_store orelse return try errWord(it, "no_store");
    const sys = sys_store orelse return try errWord(it, "no_store");
    var mpath: [64]u8 = undefined;
    if (name.len + shared.img_manifest_ext.len > mpath.len) return it.fail("install: name too long", .{});
    @memcpy(mpath[0..name.len], name);
    @memcpy(mpath[name.len .. name.len + shared.img_manifest_ext.len], shared.img_manifest_ext);
    const mp = mpath[0 .. name.len + shared.img_manifest_ext.len];
    const text = switch (try fscmds.readFileViaR(it, sys.chan, sys.buf, mp)) {
        .text => |t| t,
        .err => return try errWord(it, "not_found"),
    };
    const v = try it.parseData(text);
    if (v != .record) return try errWord(it, "bad_manifest");
    const is_module = v.record.get("image") == null;
    const blob = v.record.get(if (is_module) "source" else "image") orelse return try errWord(it, "bad_manifest");
    if (blob != .str or blob.str.len != shared.img_digest_hex_len) return try errWord(it, "bad_manifest");
    var digest: [shared.img_digest_hex_len]u8 = undefined;
    @memcpy(&digest, blob.str);
    var bytes: []const u8 = undefined;
    if (is_module) {
        bytes = switch (try fscmds.readFileViaR(it, sys.chan, sys.buf, &digest)) {
            .text => |t| t,
            .err => return try errWord(it, "unreadable"),
        };
        const have = loader.digestHex(bytes);
        if (!std.mem.eql(u8, &have, &digest)) return try errWord(it, "bad_digest");
    } else {
        const len = progload.stageDigest(sys.chan, sys.buf, &digest, &run_stage) orelse return try errWord(it, "unreadable");
        if (!run_stage.verify(len, &digest)) return try errWord(it, "bad_digest");
        bytes = run_stage.slice(len);
    }
    if (fsc.fsStat(own.chan, own.buf, &digest) == null) {
        switch (fscmds.writeFileViaR(own.chan, own.buf, &digest, bytes)) {
            .ok => {},
            .err => |e| return try errWord(it, @tagName(e)),
        }
    }
    switch (fscmds.writeFileViaR(own.chan, own.buf, mp, text)) {
        .ok => {},
        .err => |e| return try errWord(it, @tagName(e)),
    }
    var l: tty.Line = .{};
    _ = l.str("installed ").str(name).str(" into your store");
    l.flush();
    return try okv(it, .nothing);
}

// ------------------------------------------------------------- utilities

fn startsWith(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and is(s[0..prefix.len], prefix);
}

fn trim(s: []const u8) []const u8 {
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b and (s[a] == ' ' or s[a] == '\r' or s[a] == '\n')) a += 1;
    while (b > a and (s[b - 1] == ' ' or s[b - 1] == '\r' or s[b - 1] == '\n')) b -= 1;
    return s[a..b];
}
