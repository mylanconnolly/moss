//! bench — measures the machine it runs on and says so one line a
//! result (lib/perfloops.zig has the loops and the format; docs/commands/
//! bench.md the groups and how to read them).
//!
//! Three ways it runs, by its argument:
//!
//!  - 0, as a program the shell runs (`bench` at msh, which is `run bench`
//!    with the shell's figures for the cores and the memory): the groups
//!    named in its words (`machine`, `pixels`; none = both), each line to
//!    the console and the system log, and the results as a record in the
//!    `out` buffer (the shell keeps them in `state/bench/`). Its manifest
//!    grants a log and the boot archive (the build's version): nothing to
//!    spawn with and nothing to look at but itself.
//!  - 1, the `benchboot` unit: a few seconds after it starts, `machine`
//!    and `pixels` to the system log, once a boot (the Raspberry Pi's
//!    serial console is where they are read).
//!  - 2, the `bench` drill: the same, then a check that a shared buffer
//!    blends as fast as the domain's own memory (both are mapped cached;
//!    a buffer software composes in that were mapped uncached would be
//!    several times slower on a board — under QEMU's TCG, which models no
//!    caches, the check holds whatever the attribute, so it guards the
//!    loop, not the mapping).
//!
//! Its memory: 8 MB of its own statics (`own`), 2 MB of statics left
//! untouched until the fault case, an 8 MB shared buffer it creates and
//! maps (`second`), and a large one for the cases past the caches (64 MB
//! at boot, 32 MB when run from a shell, less if the machine's shared
//! memory account refuses; the case's name says the size used).

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const tty = @import("tty.zig");
const boot = @import("boot.zig");
const result = @import("result.zig");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const perf = mosslib.perfloops;

comptime {
    asm (usys.imageHeader("bench"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

const mode_boot: u64 = 1;
const mode_drill: u64 = 2;
/// The introspect grant, where a unit's `grant: [log, introspect]` puts it.
const introspect_h: u64 = @bitCast(shared.Handle{ .slot = 2, .generation = 1 });

var own: [8 << 20]u8 align(4096) = undefined;
var fresh: [2 << 20]u8 align(4096) = undefined;
var scratch: [perf.scratch_min]u8 align(4) = undefined;
var pieces: [8][]align(4096) u8 = undefined;

var glog: u64 = 0;
var console = false;

const Row = struct {
    group: []const u8,
    case: [32]u8 = undefined,
    case_len: usize = 0,
    milli: u64,
    unit: []const u8,
    line: [perf.line_max]u8 = undefined,
    line_len: usize = 0,
};
var rows: [64]Row = undefined;
var nrows: usize = 0;

fn say(line: []const u8) void {
    _ = usys.log(glog, line);
    if (console) {
        tty.out(line);
        tty.out("\r\n");
    }
}

fn sink(line: []const u8, r: perf.Result) void {
    say(line);
    if (nrows == rows.len) return;
    const row = &rows[nrows];
    row.* = .{ .group = r.group, .milli = r.milli, .unit = r.unit };
    row.case_len = @min(r.case.len, row.case.len);
    @memcpy(row.case[0..row.case_len], r.case[0..row.case_len]);
    row.line_len = line.len;
    @memcpy(row.line[0..line.len], line);
    nrows += 1;
}

fn find(case: []const u8) ?u64 {
    for (rows[0..nrows]) |r| if (std.mem.eql(u8, r.case[0..r.case_len], case)) return r.milli;
    return null;
}

var notif: u64 = 0;

fn signalSelf() void {
    _ = usys.notifySignal(notif, 1);
}

var ipc_a: u64 = 0;
var ipc_b: u64 = 0;
var server_stack: [16 << 10]u8 align(16) = undefined;

fn server(_: u64) callconv(.c) void {
    while (true) {
        const r = usys.recvMsg(ipc_a);
        if (r.err != .ok) return;
        _ = usys.replyRaw(ipc_a, .{ 1, 0, 0, 0 }, 0);
    }
}

fn callServer() void {
    _ = usys.callRaw(ipc_b, .{ 0, 0, 0, 0 }, 0);
}

/// The first quoted value after `key` in the build record.
fn field(rec: []const u8, comptime key: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, rec, key ++ ": \"") orelse return "?";
    const rest = rec[at + key.len + 3 ..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '"') orelse return "?"];
}

fn shmBuffer(pages: u64) ?[]align(4096) u8 {
    const s = usys.shmCreate(pages);
    if (s.err != .ok) return null;
    const m = usys.shmMap(s.data[0]);
    _ = usys.capDrop(s.data[0]); // the mapping keeps its own ref
    if (m.err != .ok) return null;
    return @as([*]align(4096) u8, @ptrFromInt(m.data[0]))[0 .. pages * 4096];
}

fn wordsIter(text: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, text, 0);
}

export fn umain(log_h: u64, chan_h: u64, arg: u64, blob_va: u64, blob_len: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    if (setup.cap(.console) != 0 and setup.cap(.console_buf) != 0) {
        tty.attach(&setup);
        console = true;
    }
    const blob: []const u8 = if (blob_va != 0) @as([*]const u8, @ptrFromInt(blob_va))[0..blob_len] else &.{};
    const rec = shared.marcFind(blob, "conf/build.msh") orelse "";

    var want_machine = false;
    var want_pixels = false;
    var cores: u64 = 0;
    var ram_mb: u64 = 0;
    if (arg & (mode_boot | mode_drill) != 0) {
        want_machine = true;
        want_pixels = true;
        const si = usys.sysInfo(introspect_h);
        if (si.err == .ok) {
            ram_mb = si.data[1] >> 20;
            cores = si.data[2];
        }
        // After the start's own rush: what is measured is the machine,
        // not init bringing the rest of the system up.
        if (arg & mode_boot != 0) usys.sleepMs(6000);
    } else {
        var it = wordsIter(setup.argWords());
        while (it.next()) |w| {
            if (w.len == 0) continue;
            if (std.mem.eql(u8, w, "--list") or std.mem.eql(u8, w, "list")) {
                say("bench: groups machine pixels script web (script and web run as the units benchjs and benchweb)");
                usys.exit(0);
            } else if (std.mem.startsWith(u8, w, "--cores=")) {
                cores = std.fmt.parseInt(u64, w[8..], 10) catch 0;
            } else if (std.mem.startsWith(u8, w, "--ram=")) {
                ram_mb = std.fmt.parseInt(u64, w[6..], 10) catch 0;
            } else if (std.mem.eql(u8, w, "machine")) {
                want_machine = true;
            } else if (std.mem.eql(u8, w, "pixels")) {
                want_pixels = true;
            } else {
                var b: [perf.line_max]u8 = undefined;
                say(std.fmt.bufPrint(&b, "bench: no group {s} here (bench --list)", .{w[0..@min(w.len, 32)]}) catch "bench: no such group");
                usys.exit(2);
            }
        }
        if (!want_machine and !want_pixels) {
            want_machine = true;
            want_pixels = true;
        }
    }

    const n = usys.notifyCreate();
    if (n.err == .ok) notif = n.data[0];
    const ch = usys.chanCreate();
    var have_ipc = false;
    if (ch.err == .ok) {
        ipc_a = ch.data[0];
        ipc_b = ch.data[1];
        have_ipc = usys.threadCreate(server, 0, &server_stack) == .ok;
    }

    // The memory: every buffer touched before it is timed, but `fresh`.
    @memset(&own, 1);
    const second = shmBuffer((8 << 20) / 4096) orelse {
        say("bench: no 8 MB shared buffer to be had; nothing measured");
        usys.exit(4);
    };
    @memset(second, 2);
    // The large buffer, in shared buffers of 8 MB (one may be at most
    // 2250 pages): 64 MB at boot, 32 MB from a shell, fewer pieces if
    // the machine's shared-memory account says no (the cases name the
    // size they had).
    const want_pieces: usize = if (arg & (mode_boot | mode_drill) != 0) 8 else 4;
    var npieces: usize = 0;
    while (npieces < want_pieces) : (npieces += 1) {
        pieces[npieces] = shmBuffer((8 << 20) / 4096) orelse break;
        @memset(pieces[npieces], 3);
    }
    if (npieces % 2 == 1) npieces -= 1;
    // The blend target: a shared buffer other than `second`.
    const blend_to = shmBuffer((8 << 20) / 4096);
    if (blend_to) |t| @memset(t, 4);

    const e: perf.Env = .{
        .now = usys.cycles,
        .hz = usys.cycleHz(),
        .sink = sink,
        .scratch = &scratch,
        .own = &own,
        .second = second,
        .shared = blend_to,
        .big = pieces[0..npieces],
        .fresh = &fresh,
        .syscall = if (notif != 0) signalSelf else null,
        .ipc = if (have_ipc) callServer else null,
        .case_ms = if (arg & mode_drill != 0) 60 else 120,
    };
    var b: [perf.line_max]u8 = undefined;
    const start = perf.startLine(&b, &e, field(rec, "version"), field(rec, "board"), cores, ram_mb);
    var start_buf: [perf.line_max]u8 = undefined;
    @memcpy(start_buf[0..start.len], start);
    say(start);
    const t0 = usys.cycles();
    if (want_machine) perf.machine(&e);
    if (want_pixels) perf.pixels(&e);
    var d: [perf.line_max]u8 = undefined;
    const done = perf.doneLine(&d, &e, nrows, usys.cycles() - t0);
    say(done);

    if (arg & mode_drill != 0) {
        // The shared buffer against the domain's own memory, the same
        // loop over each: a mapping that were not cached would show here
        // on a board (and the drill only proves the loop under TCG).
        const own_b = find("fill50-8M-own") orelse 0;
        const shm_b = find("fill50-8M-shm") orelse 0;
        if (own_b == 0 or shm_b == 0 or shm_b > 3 * own_b) {
            var l: [perf.line_max]u8 = undefined;
            _ = usys.warn(glog, std.fmt.bufPrint(&l, "bench: drill FAILED: a half-transparent fill on shm {d} vs own {d} (thousandths of ns/px)", .{ shm_b, own_b }) catch "bench: drill FAILED");
            usys.exit(3);
        }
        say("bench: drill ok");
    }

    // The results as a record for whoever ran it: the first and last
    // lines, and a table of the rest (`bench | get results`).
    var res = result.Result.init();
    const a = res.allocator();
    const cols = [_][]const u8{ "group", "case", "value", "unit", "line" };
    const table_rows = a.alloc([]const mshl.Value, nrows) catch usys.exit(0);
    for (rows[0..nrows], 0..) |*r, i| {
        const row = a.alloc(mshl.Value, cols.len) catch usys.exit(0);
        row[0] = .{ .str = r.group };
        row[1] = .{ .str = a.dupe(u8, r.case[0..r.case_len]) catch "" };
        row[2] = .{ .int = @intCast(r.milli) };
        row[3] = .{ .str = r.unit };
        row[4] = .{ .str = a.dupe(u8, r.line[0..r.line_len]) catch "" };
        table_rows[i] = row;
    }
    const keys = [_][]const u8{ "start", "results", "done" };
    const vals = a.alloc(mshl.Value, 3) catch usys.exit(0);
    vals[0] = .{ .str = a.dupe(u8, start_buf[0..start.len]) catch "" };
    vals[1] = .{ .table = .{ .cols = &cols, .rows = table_rows } };
    vals[2] = .{ .str = a.dupe(u8, done) catch "" };
    _ = res.deliver(&setup, .{ .record = .{ .keys = &keys, .vals = vals } });
    usys.exit(0);
}
