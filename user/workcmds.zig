//! Workers for mshl hosts that hold a spawner: `spawn { handler }` runs
//! the handler block in another domain (an mshrun worker stage) behind a
//! typed channel, and `x | call $w` sends `x` to it and gets the
//! handler's value back — the handler runs there with `$in = x`. Only
//! data crosses (the `remote` rule); captures do not, so the block sees
//! `$in` and nothing of the caller's scope. A worker lives across calls
//! until its handle is dropped or `close`d, which destroys its domain
//! totally (crash-only) — the caller owns the handle, so a script's exit
//! kills its live workers and leaves no orphan.
//!
//! The channel and the shared buffer are the same shape the remote stage
//! uses: a small message (`shared.WorkReq`/`WorkResp`) carries the
//! lengths, the value itself is an mshl data literal in the buffer.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const fsc = @import("fsclient.zig");
const netcmds = @import("netcmds.zig");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const Value = mshl.Value;
const Shape = mshl.Shape;

/// The host wires these once: the spawner cap, and a way to load the
/// mshrun image into a stage (returning the stage handle, verified) —
/// which needs the host's own store lookup, so it is a callback.
pub const LoadFn = *const fn (it: *mshl.Interp) ?u64;
var spawner: u64 = 0;
var loadStage: ?LoadFn = null;
var fs_chan: u64 = 0;
var fs_buf: [*]u8 = undefined;
/// The fabric channel, when the host holds one: `publish`/`lookup` offer
/// a worker to the pool and reach one there. 0 = no fabric.
var fab_chan: u64 = 0;
/// init's front channel, when the host holds one: `dial` reaches a
/// durable service unit through it (init starts and supervises it).
var init_chan: u64 = 0;
/// The host's log, for the unit table's change notes (a drill reads them).
pub var log_h: u64 = 0;
/// A cap that reads the machine's ledger (`domain_list`): the spawner
/// when we have one, else an introspect grant; 0 = neither.
pub var introspect: u64 = 0;
/// The machine's init, for `machine-launch` / `machine-unit-up` /
/// `machine-unit-stop`: a session app holds the session's init as `init`
/// and, if an administrator's, the machine's as `sysinit`; a system unit
/// has one init and it is the machine's. 0 = neither.
pub var machine_init: u64 = 0;

pub fn setup(spawner_cap: u64, load: LoadFn, view_chan: u64, view_buf: [*]u8, fabric: u64, init: u64) void {
    spawner = spawner_cap;
    loadStage = load;
    fs_chan = view_chan;
    fs_buf = view_buf;
    fab_chan = fabric;
    init_chan = init;
}

const buf_pages = shared.fab_bulk_pages; // 8 pages / 32 KB, like a remote stage
const max_workers = 4;

const Worker = struct {
    used: bool = false,
    /// Bumped per spawn: a handle names slot and generation, so a stale
    /// handle cannot drive the worker that took its slot.
    gen: u32 = 0,
    chan: u64 = 0, // our end of the worker's channel
    ctl: u64 = 0, // the worker domain's control cap (for teardown)
    /// A dispatch is outstanding: the worker is computing (or its result
    /// waits unclaimed), and `await`/`race` will collect it.
    pending: bool = false,
    /// This worker's bit in the shared doorbell (its slot index).
    bit: u6 = 0,
    /// Offered to the pool by `publish`: reached only through `lookup`
    /// now, so a direct `call`/`dispatch` is refused (its buffer is the
    /// looker-up's).
    published: bool = false,
    shm: u64 = 0,
    buf: [*]u8 = undefined,
    buf_len: usize = 0,
};
var workers: [max_workers]Worker = @splat(.{});
/// The doorbell every worker rings when a dispatch finishes (created on
/// first spawn), and the bits seen so far but not yet collected — how
/// `race` learns which worker completed first.
var doorbell: u64 = 0;
var ready_mask: u64 = 0;

pub const Conn = u64;

fn idOf(idx: usize) Conn {
    return @as(u64, workers[idx].gen) << 8 | idx;
}

fn slotOf(c: Conn) ?*Worker {
    const idx: usize = @intCast(c & 0xff);
    if (idx >= max_workers) return null;
    const w = &workers[idx];
    if (!w.used or w.gen != c >> 8) return null;
    return w;
}

const SpawnOut = union(enum) { conn: Conn, failed: []const u8 };

/// A worker's memory: the mshrun image charged at spawn — 2328 KB
/// loaded, 5412 KB of lazily populated .bss and a 512 KB stack, 8252 KB
/// on 2026-10-09 (the image header's `load_size`, `mem_size` and
/// `stack_pages`) — and ~450 KB over it. The 8 MB before had 4 KB of
/// room: a 64 KB growth of mshrun's statics (page-event records that
/// hold a whole URL) refused every remote spawn on the guest node, and
/// the chain dump showed the parent fine — the child's own account was
/// the one short. The AMD64 image and stack exceed 8 MB outright, so
/// the budget is 12 MB on either port. A host that spawns a worker
/// budgets for this plus its own image.
const worker_user_kb: u64 = 12 << 10;
const worker_kobj_kb: u64 = 1 << 10;

/// Spawn a worker running `handler_src` (the block's body, a script that
/// reads `$in`). The mshrun image must already be staged; `stage_handle`
/// is what the loader returned.
fn spawnWorker(stage_handle: u64, handler_src: []const u8) SpawnOut {
    if (handler_src.len > buf_pages * 4096) return .{ .failed = "the handler is too large" };
    var idx: usize = 0;
    while (idx < max_workers and workers[idx].used) idx += 1;
    if (idx == max_workers) return .{ .failed = "too_many" };

    const ch = usys.chanCreate();
    if (ch.err != .ok) return .{ .failed = "out of channels" };
    // A finished worker is reaped asynchronously and its memory charged
    // until then: a refusal for room is retried for a moment first.
    var sp = usys.spawn(spawner, stage_handle, 2, ch.data[0], shared.SpawnFlags.grant_log | shared.SpawnFlags.chan_side_a, usys.kbLimits(worker_kobj_kb, worker_user_kb));
    var tries: usize = 0;
    while (sp.err == .no_space and tries < 50) : (tries += 1) {
        usys.sleepMs(20);
        sp = usys.spawn(spawner, stage_handle, 2, ch.data[0], shared.SpawnFlags.grant_log | shared.SpawnFlags.chan_side_a, usys.kbLimits(worker_kobj_kb, worker_user_kb));
    }
    _ = usys.capDrop(ch.data[0]);
    if (sp.err != .ok) {
        _ = usys.capDrop(ch.data[1]);
        return .{ .failed = "refused" };
    }
    const chan = ch.data[1];
    const ctl = sp.data[0];

    const sh = usys.shmCreate(buf_pages);
    if (sh.err != .ok) {
        tearDown(ctl, chan, 0, 0);
        return .{ .failed = "out of shared memory" };
    }
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) {
        _ = usys.capDrop(sh.data[0]);
        tearDown(ctl, chan, 0, 0);
        return .{ .failed = "cannot map the buffer" };
    }
    const buf: [*]u8 = @ptrFromInt(m.data[0]);

    switch (usys.callTyped(shared.WorkReq, shared.WorkResp, chan, .attach_buf, sh.data[0])) {
        .ok => |rep| if (rep != .ok) {
            tearDown(ctl, chan, sh.data[0], m.data[0]);
            return .{ .failed = "the worker refused the buffer" };
        },
        .err => {
            tearDown(ctl, chan, sh.data[0], m.data[0]);
            return .{ .failed = "the worker did not start" };
        },
    }
    // The worker is our agent: hand it a filesystem view so its handler
    // can read and write files. It must be a FRESH view (its own badge),
    // derived from ours — a shared badge would make the worker's own
    // attached buffer displace ours on the same view. Best-effort: a
    // worker still computes if the view cannot be given.
    if (fs_chan != 0) {
        if (fsc.fsDerive(fs_chan, fs_buf, "", false)) |wv| {
            _ = usys.callTyped(shared.WorkReq, shared.WorkResp, chan, .attach_view, wv);
            _ = usys.capDrop(wv); // the worker holds its own ref now
        }
    }
    // A doorbell for race: one notification the caller waits on, which
    // every worker rings (with its own bit) when a dispatch finishes.
    // Best-effort — without it a worker still computes; only `race`
    // needs it.
    if (doorbell == 0) {
        const n = usys.notifyCreate();
        if (n.err == .ok) doorbell = n.data[0];
    }
    if (doorbell != 0) {
        _ = usys.callTyped(shared.WorkReq, shared.WorkResp, chan, .{ .attach_bell = .{ .bit = idx } }, doorbell);
    }
    @memcpy(buf[0..handler_src.len], handler_src);
    switch (usys.callTyped(shared.WorkReq, shared.WorkResp, chan, .{ .handler = .{ .len = handler_src.len } }, 0)) {
        .ok => |rep| if (rep != .ok) {
            tearDown(ctl, chan, sh.data[0], m.data[0]);
            return .{ .failed = "the worker refused the handler" };
        },
        .err => {
            tearDown(ctl, chan, sh.data[0], m.data[0]);
            return .{ .failed = "the worker vanished setting the handler" };
        },
    }

    const w = &workers[idx];
    w.* = .{ .used = true, .gen = w.gen +% 1, .bit = @intCast(idx), .chan = chan, .ctl = ctl, .shm = sh.data[0], .buf = buf, .buf_len = m.data[1] * 4096 };
    return .{ .conn = idOf(idx) };
}

/// Destroy a worker's domain and drop every cap we hold for it. Total
/// and immediate — the crash-only teardown.
fn tearDown(ctl: u64, chan: u64, shm: u64, buf_va: u64) void {
    if (ctl != 0) _ = usys.domainDestroy(ctl);
    if (buf_va != 0) _ = usys.shmUnmap(buf_va);
    if (shm != 0) _ = usys.capDrop(shm);
    if (chan != 0) _ = usys.capDrop(chan);
    if (ctl != 0) _ = usys.capDrop(ctl);
}

pub fn close(c: Conn) void {
    const w = slotOf(c) orelse return;
    tearDown(w.ctl, w.chan, w.shm, @intFromPtr(w.buf));
    w.used = false;
}

fn dropWorker(_: *anyopaque, _: []const u8, id: u64) void {
    close(id);
}

// ------------------------------ isolation helpers for other hosts ----
//
// A host (the GUI runtime) can run one of its own mshl functions in a
// worker domain for crash-isolation, without going through the `spawn`
// command: reconstruct the function as a script that reads `$in`, spawn
// it once, and `call` it per event. A crashed `call` comes back as
// `.crashed` (the domain died) so the host re-spawns and carries on —
// only data crosses, the same rule as `spawn`.

/// Whether this host can spawn workers at all (holds a spawner and a way
/// to stage the worker image).
pub fn canSpawn() bool {
    return spawner != 0 and loadStage != null;
}

/// Spawn a persistent worker running `handler_src` (a script reading
/// `$in`). Returns its Conn, or null if spawning failed. `close` tears
/// it down; the host owns it.
pub fn spawnBlock(it: *mshl.Interp, handler_src: []const u8) ?Conn {
    const stage_handle = loadStage.?(it) orelse return null;
    return switch (spawnWorker(stage_handle, handler_src)) {
        .conn => |c| c,
        .failed => null,
    };
}

/// The outcome of running a worker once, for a host that isolates its
/// own callback: `.value` is the handler's returned value, unwrapped (no
/// result envelope). `.raised` is the handler's own error (it ran but
/// failed — the worker is alive; its message is the value). `.crashed`
/// is a dead worker (its domain faulted, or refused the call) — the
/// caller should re-spawn. Both `.raised` and `.crashed` mean "the call
/// did not produce a value"; only `.crashed` needs a re-spawn.
pub const CallOut = union(enum) { value: Value, raised: Value, crashed };

/// Run a persistent worker once with `$in = in_val`, returning a
/// `CallOut`. Unlike `call`, this keeps the crash and the handler's own
/// error distinct, so a host can hold its last good state across either.
pub fn callConn(it: *mshl.Interp, c: Conn, in_val: Value) mshl.Error!CallOut {
    const w = slotOf(c) orelse return .crashed;
    if (w.pending) return .crashed;
    const len = switch (try loadRequest(it, w, in_val)) {
        .len => |n| n,
        .err => |e| return .{ .raised = e },
    };
    return switch (usys.callTyped(shared.WorkReq, shared.WorkResp, w.chan, .{ .call = .{ .len = len } }, 0)) {
        .ok => |rep| switch (rep) {
            // The handler's value as a data literal — parsed to the raw
            // value, not the ok/err envelope `replyToValue` builds.
            .value => |v| blk: {
                if (v.len == 0) break :blk .{ .value = .nothing };
                if (v.len > w.buf_len) break :blk .crashed;
                const text = try it.arena.dupe(u8, w.buf[0..v.len]);
                break :blk .{ .value = try mshl.tableize(it.arena, try it.parseData(text)) };
            },
            .ok => .{ .value = .nothing },
            .failed => |e| .{ .raised = .{ .str = try it.arena.dupe(u8, w.buf[0..@min(e.len, w.buf_len)]) } },
            .refused => .crashed,
        },
        .err => .crashed,
    };
}

// ---------------------------------------------------------- services
//
// A worker `publish`ed to the pool is reached elsewhere by `lookup`,
// which hands back a channel to it; a `service` handle wraps that
// channel with its own shared buffer, and `call` on it speaks the same
// worker protocol (the fabric proxies the buffer across the wire). One
// client at a time for now: the buffer is the looker-up's.

const max_services = 4;
const Service = struct {
    used: bool = false,
    gen: u32 = 0,
    chan: u64 = 0,
    shm: u64 = 0,
    buf: [*]u8 = undefined,
    buf_len: usize = 0,
    attached: bool = false,
};
var services: [max_services]Service = @splat(.{});

fn svcId(idx: usize) Conn {
    return @as(u64, services[idx].gen) << 8 | idx;
}
fn svcSlot(c: Conn) ?*Service {
    const idx: usize = @intCast(c & 0xff);
    if (idx >= max_services) return null;
    const sv = &services[idx];
    if (!sv.used or sv.gen != c >> 8) return null;
    return sv;
}

fn closeService(c: Conn) void {
    const sv = svcSlot(c) orelse return;
    if (sv.attached) _ = usys.shmUnmap(@intFromPtr(sv.buf));
    if (sv.shm != 0) _ = usys.capDrop(sv.shm);
    if (sv.chan != 0) _ = usys.capDrop(sv.chan);
    sv.used = false;
}

fn dropService(_: *anyopaque, _: []const u8, id: u64) void {
    closeService(id);
}

// A signal: a notification this script waits on (`wait`), publishable to
// the pool so a peer can ring it by name (`notify NODE NAME`). The cap is
// shared — the script keeps waiting on it while a copy goes to fabsvc.
const max_signals = 8;
const Signal = struct { used: bool = false, gen: u32 = 0, notif: u64 = 0 };
var signals: [max_signals]Signal = @splat(.{});

fn sigId(idx: usize) u64 {
    return @as(u64, signals[idx].gen) << 8 | idx;
}
fn sigSlot(c: u64) ?*Signal {
    const idx: usize = @intCast(c & 0xff);
    if (idx >= max_signals) return null;
    const s = &signals[idx];
    if (!s.used or s.gen != c >> 8) return null;
    return s;
}
fn closeSignal(c: u64) void {
    const s = sigSlot(c) orelse return;
    if (s.notif != 0) _ = usys.capDrop(s.notif);
    s.used = false;
}
fn dropSignal(_: *anyopaque, _: []const u8, id: u64) void {
    closeSignal(id);
}
fn newSignalHandle(it: *mshl.Interp) mshl.Error!Value {
    var idx: usize = 0;
    while (idx < max_signals and signals[idx].used) idx += 1;
    if (idx == max_signals) return try errResult(it, "too many signals");
    const n = usys.notifyCreate();
    if (n.err != .ok) return try errResult(it, "the kernel gave no notification");
    const s = &signals[idx];
    s.* = .{ .used = true, .gen = s.gen +% 1, .notif = n.data[0] };
    return try okResult(it, try it.newHandle("signal", sigId(idx), &signals, dropSignal));
}

/// Give the service its own shared buffer the first time it is called.
fn ensureServiceBuf(sv: *Service) bool {
    if (sv.attached) return true;
    const sh = usys.shmCreate(buf_pages);
    if (sh.err != .ok) return false;
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) {
        _ = usys.capDrop(sh.data[0]);
        return false;
    }
    switch (usys.callTyped(shared.WorkReq, shared.WorkResp, sv.chan, .attach_buf, sh.data[0])) {
        .ok => |rep| if (rep != .ok) {
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.capDrop(sh.data[0]);
            return false;
        },
        .err => {
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.capDrop(sh.data[0]);
            return false;
        },
    }
    sv.shm = sh.data[0];
    sv.buf = @ptrFromInt(m.data[0]);
    sv.buf_len = m.data[1] * 4096;
    sv.attached = true;
    return true;
}

fn callService(it: *mshl.Interp, sv: *Service, in_val: Value) mshl.Error!Value {
    if (!ensureServiceBuf(sv)) return try errResult(it, "cannot attach a buffer to the service");
    var in_text: std.ArrayList(u8) = .empty;
    if (in_val != .nothing) try mshl.writeData(in_val, it.arena, &in_text);
    if (in_text.items.len > sv.buf_len) return try errResult(it, "the request is larger than the buffer");
    @memcpy(sv.buf[0..in_text.items.len], in_text.items);
    return switch (usys.callTyped(shared.WorkReq, shared.WorkResp, sv.chan, .{ .call = .{ .len = in_text.items.len } }, 0)) {
        .ok => |rep| try replyToValue(it, sv.buf, sv.buf_len, rep),
        .err => try errResult(it, "the service vanished"),
    };
}

/// The fabric's error as a word, for a publish/lookup result.
fn fabErr(code: u64) []const u8 {
    const e = std.enums.fromInt(shared.FabErr, code) orelse return "error";
    return @tagName(e);
}

/// Offer a worker to the pool under a service id. The worker's channel
/// (our client end) becomes the export; remote callers reach the worker
/// through it, the fabric proxying their buffer. The worker is then
/// reached only through `lookup` — its buffer is the looker-up's.
fn publishWorker(it: *mshl.Interp, name: []const u8, w: *Worker) mshl.Error!Value {
    if (w.published) return try errResult(it, "the worker is already published");
    if (w.pending) return try errResult(it, "the worker is running; await it first");
    const nw = shared.strToWords(name);
    return switch (usys.callTyped(shared.FabReq, shared.FabResp, fab_chan, .{ .publish = .{ .a = nw[0], .b = nw[1] } }, w.chan)) {
        .ok => |rep| switch (rep) {
            .ok => blk: {
                w.published = true;
                break :blk try okResult(it, .nothing);
            },
            .fab_err => |e| try errResult(it, fabErr(e.code)),
            else => try errResult(it, "the fabric gave an unexpected reply"),
        },
        .err => try errResult(it, "the fabric did not answer"),
    };
}

/// Publish a signal to the pool under `name`: a copy of the notification
/// cap goes to fabsvc (we keep ours to `wait` on it), which rings it when
/// a peer `notify`s that name.
fn publishSignal(it: *mshl.Interp, name: []const u8, notif: u64) mshl.Error!Value {
    const nw = shared.strToWords(name);
    return switch (usys.callTyped(shared.FabReq, shared.FabResp, fab_chan, .{ .publish_signal = .{ .a = nw[0], .b = nw[1] } }, notif)) {
        .ok => |rep| switch (rep) {
            .ok => try okResult(it, .nothing),
            .fab_err => |e| try errResult(it, fabErr(e.code)),
            else => try errResult(it, "the fabric gave an unexpected reply"),
        },
        .err => try errResult(it, "the fabric did not answer"),
    };
}

/// Ring the signal `node` published under `name`, carrying `bits`. Ok once
/// the fabric sent it (a reachable member); an err if not.
fn signalRemote(it: *mshl.Interp, node: u64, name: []const u8, bits: u64) mshl.Error!Value {
    const nw = shared.strToWords(name);
    return switch (usys.callTyped(shared.FabReq, shared.FabResp, fab_chan, .{ .signal = .{ .a = nw[0], .b = nw[1], .node_bits = shared.packNodeBits(node, bits) } }, 0)) {
        .ok => |rep| switch (rep) {
            .ok => try okResult(it, .nothing),
            .fab_err => |e| try errResult(it, fabErr(e.code)),
            else => try errResult(it, "the fabric gave an unexpected reply"),
        },
        .err => try errResult(it, "the fabric did not answer"),
    };
}

/// Wrap a channel to a service (from lookup or dial) as a callable
/// `service` handle; drops the channel and errs if no slot is free.
fn newServiceHandle(it: *mshl.Interp, chan: u64) mshl.Error!Value {
    var idx: usize = 0;
    while (idx < max_services and services[idx].used) idx += 1;
    if (idx == max_services) {
        _ = usys.capDrop(chan);
        return try errResult(it, "too many services");
    }
    const sv = &services[idx];
    sv.* = .{ .used = true, .gen = sv.gen +% 1, .chan = chan };
    return try okResult(it, try it.newHandle("service", svcId(idx), &services, dropService));
}

/// Look up a published service on `node` and wrap the channel the fabric
/// hands back as a callable `service` handle.
fn lookupService(it: *mshl.Interp, node: u64, name: []const u8) mshl.Error!Value {
    const nw = shared.strToWords(name);
    return switch (usys.callTypedCap(shared.FabReq, shared.FabResp, fab_chan, .{ .lookup = .{ .node = node, .a = nw[0], .b = nw[1] } }, 0)) {
        .ok => |ok| switch (ok.rep) {
            .found => blk: {
                if (ok.cap == 0) break :blk try errResult(it, "the fabric handed back no channel");
                break :blk try newServiceHandle(it, ok.cap);
            },
            .fab_err => |e| try errResult(it, fabErr(e.code)),
            else => try errResult(it, "the fabric gave an unexpected reply"),
        },
        .err => try errResult(it, "the fabric did not answer"),
    };
}

/// Dial a durable service unit on another node through the fabric: the
/// peer's init starts and supervises it, and hands a channel back that
/// we wrap as a callable `service` handle — the same as a local dial,
/// only the node is elsewhere (transparent clustering).
fn remoteConnect(it: *mshl.Interp, node: u64, name: []const u8) mshl.Error!Value {
    const w = shared.strToWords(name);
    return switch (usys.callTypedCap(shared.FabReq, shared.FabResp, fab_chan, .{ .remote_connect = .{ .node = node, .a = w[0], .b = w[1] } }, 0)) {
        .ok => |ok| switch (ok.rep) {
            .found => blk: {
                if (ok.cap == 0) break :blk try errResult(it, "the fabric handed back no channel");
                break :blk try newServiceHandle(it, ok.cap);
            },
            .fab_err => |e| try errResult(it, fabErr(e.code)),
            else => try errResult(it, "the fabric gave an unexpected reply"),
        },
        .err => try errResult(it, "the fabric did not answer"),
    };
}

const max_unit_rows = 128;
const UnitSort = enum { name, state, cpu, mem, threads, restarts };

/// What the table logged last time, so the log carries only changes: the
/// row order (a drill finds a unit's row by it) and each unit's running
/// flag (a stop shows as a flip). Bounded by the unit table.
var rows_order_hash: u64 = 0;
/// The catalog read per table build: 30 KB, far too big for the
/// evaluation arena's blocks, so it lives here (one build at a time).
var unit_catalog: @import("appsclient.zig").Catalog = .{};
var rows_seen: [max_unit_rows]struct { name: [16]u8, up: bool } = undefined;
var rows_nseen: usize = 0;
/// Each unit's last sixty CPU readings (permille, newest last), kept
/// between calls for the table's History column; a unit's slot follows
/// its name, so a restart keeps its line.
const unit_history_len = 60;
var unit_hist: [max_unit_rows]struct { name: [16]u8, samples: [unit_history_len]u16, len: usize } = undefined;
var unit_nhist: usize = 0;

fn unitHistory(a: std.mem.Allocator, name: [16]u8, pm: u64) mshl.Error!Value {
    var slot: ?usize = null;
    for (unit_hist[0..unit_nhist], 0..) |*h, i| if (std.mem.eql(u8, &h.name, &name)) {
        slot = i;
    };
    if (slot == null and unit_nhist < max_unit_rows) {
        unit_hist[unit_nhist] = .{ .name = name, .samples = @splat(0), .len = 0 };
        slot = unit_nhist;
        unit_nhist += 1;
    }
    const h = &unit_hist[slot orelse return .{ .list = &.{} }];
    std.mem.copyForwards(u16, h.samples[0 .. unit_history_len - 1], h.samples[1..unit_history_len]);
    h.samples[unit_history_len - 1] = @intCast(@min(pm, 1000));
    if (h.len < unit_history_len) h.len += 1;
    const vals = try a.alloc(Value, h.len);
    for (vals, h.samples[unit_history_len - h.len ..]) |*v, s| v.* = .{ .int = s };
    return .{ .list = vals };
}

fn cpuPermille(r: *const shared.UnitRec) u64 {
    return r.cpu;
}
fn userUsedKb(r: *const shared.UnitRec) u64 {
    return r.user_kb >> 32;
}

/// The Activity table: init's unit list joined with the app catalog (a
/// unit with an `app:` record shows under its display name and icon), as
/// list rows `{ id, cells, icon }` in the order asked for, with the
/// totals and the selected unit's facts (`have`, `up`, `name`, `window`)
/// beside them, so the script never searches the rows. Everything is
/// arena-owned so the GUI can hold the rows across renders.
fn unitRows(it: *mshl.Interp, sort_name: []const u8, selected: []const u8) mshl.Error!Value {
    const a = it.arena;
    const sort = std.meta.stringToEnum(UnitSort, sort_name) orelse .name;
    // The units.
    const sh = usys.shmCreate(2);
    if (sh.err != .ok) return it.fail("unit-rows: out of shared memory", .{});
    defer _ = usys.capDrop(sh.data[0]);
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return it.fail("unit-rows: cannot map the buffer", .{});
    defer _ = usys.shmUnmap(m.data[0]);
    const buf: [*]u8 = @ptrFromInt(m.data[0]);
    const listed = switch (usys.callTyped(shared.InitRequest, shared.InitReply, init_chan, .list, sh.data[0])) {
        .ok => |rep| switch (rep) {
            .listed => |l| @min(l.n, max_unit_rows),
            else => return it.fail("unit-rows: bad reply from init", .{}),
        },
        .err => return it.fail("unit-rows: init unreachable", .{}),
    };
    // The table is what runs, ran, or can be launched: every app (a
    // "Launch" target), and a service only once it has been up (a unit
    // file nobody started is not activity — init knows a hundred of them).
    var recs: [max_unit_rows]shared.UnitRec = undefined;
    var n: usize = 0;
    for (0..listed) |i| {
        const r = shared.UnitRec.decode(buf[i * shared.UnitRec.size ..][0..shared.UnitRec.size]);
        if (r.up == 0 and r.app == 0 and r.restarts == 0 and r.stopped == 0 and r.exit_code == 0) continue;
        recs[n] = r;
        n += 1;
    }
    // The catalog: display names, icons and window titles for the apps.
    const catalog = &unit_catalog;
    catalog.* = .{};
    _ = catalog.refresh();
    var apps: [max_unit_rows]?*const shared.apps.Record = @splat(null);
    var names: [max_unit_rows][]const u8 = undefined;
    for (0..n) |i| {
        names[i] = recs[i].nameSlice();
        for (catalog.records[0..catalog.len]) |*app| {
            if (std.mem.eql(u8, std.mem.sliceTo(&app.unit, 0), names[i])) {
                apps[i] = app;
                names[i] = std.mem.sliceTo(&app.name, 0);
            }
        }
    }
    // The order: the sort column, descending for the costs, ties by name.
    var order: [max_unit_rows]usize = undefined;
    for (0..n) |i| order[i] = i;
    const Ctx = struct {
        recs: []const shared.UnitRec,
        names: []const []const u8,
        sort: UnitSort,
        fn less(ctx: @This(), x: usize, y: usize) bool {
            const rx = &ctx.recs[x];
            const ry = &ctx.recs[y];
            const kx: u64 = switch (ctx.sort) {
                .name => 0,
                .state => rx.up,
                .cpu => cpuPermille(rx),
                .mem => userUsedKb(rx),
                .threads => rx.threads,
                .restarts => rx.restarts,
            };
            const ky: u64 = switch (ctx.sort) {
                .name => 0,
                .state => ry.up,
                .cpu => cpuPermille(ry),
                .mem => userUsedKb(ry),
                .threads => ry.threads,
                .restarts => ry.restarts,
            };
            if (kx != ky) return kx > ky;
            return std.ascii.lessThanIgnoreCase(ctx.names[x], ctx.names[y]);
        }
    };
    std.mem.sort(usize, order[0..n], Ctx{ .recs = recs[0..n], .names = names[0..n], .sort = sort }, Ctx.less);
    // The rows and the totals.
    const rows = try a.alloc(Value, n);
    var running: i64 = 0;
    var mem_kb: u64 = 0;
    var cpu_pm: u64 = 0;
    var order_hash: u64 = 0xcbf29ce484222325;
    var sel_have = false;
    var sel_up = false;
    var sel_name: []const u8 = selected;
    var sel_window: []const u8 = "";
    for (order[0..n], 0..) |i, ri| {
        const r = &recs[i];
        if (std.mem.eql(u8, r.nameSlice(), selected)) {
            sel_have = true;
            sel_up = r.up != 0;
            sel_name = names[i];
            sel_window = if (apps[i]) |app| std.mem.sliceTo(&app.window, 0) else "";
        }
        if (r.up != 0) running += 1;
        mem_kb += userUsedKb(r);
        cpu_pm += cpuPermille(r);
        for (r.nameSlice()) |c| order_hash = (order_hash ^ c) *% 0x100000001b3;
        order_hash = (order_hash ^ 0x1f) *% 0x100000001b3;
        const state = if (r.up != 0) "Running" else if (r.stopped != 0) "Stopped" else if (r.exit_code != 0) try std.fmt.allocPrint(a, "Crashed ({d})", .{r.exit_code}) else "Not running";
        const pm = cpuPermille(r);
        const cells = try a.alloc(Value, 7);
        cells[0] = .{ .str = try a.dupe(u8, names[i]) };
        cells[1] = .{ .str = try a.dupe(u8, state) };
        cells[2] = .{ .str = if (r.up != 0) try std.fmt.allocPrint(a, "{d}.{d}%", .{ pm / 10, pm % 10 }) else "" };
        const used = userUsedKb(r);
        cells[3] = .{ .str = if (r.up != 0) try std.fmt.allocPrint(a, "{s} / {s}", .{ try shared.sizes.alloc(a, used << 10), try shared.sizes.alloc(a, (r.user_kb & 0xffff_ffff) << 10) }) else "" };
        cells[4] = .{ .str = if (r.up != 0) try std.fmt.allocPrint(a, "{d}", .{r.threads}) else "" };
        cells[5] = .{ .str = if (r.restarts == 0) "" else try std.fmt.allocPrint(a, "{d} / {d}", .{ r.restarts, r.max_restarts }) };
        cells[6] = try unitHistory(a, r.name, if (r.up != 0) pm else 0);
        rows[ri] = try mshl.toValue(a, .{
            .id = try a.dupe(u8, r.nameSlice()),
            .cells = Value{ .list = cells },
            .icon = try a.dupe(u8, if (apps[i]) |app| std.mem.sliceTo(&app.icon, 0) else "std"),
        });
    }
    noteRows(recs[0..n], order[0..n], order_hash);
    return try mshl.toValue(a, .{
        .rows = Value{ .list = rows },
        .running = running,
        .mem_kb = @as(i64, @intCast(mem_kb)),
        .cpu_pm = @as(i64, @intCast(cpu_pm)),
        .summary = try std.fmt.allocPrint(a, "{d} running \u{00b7} {s} \u{00b7} CPU {d}.{d}%", .{ running, try shared.sizes.alloc(a, mem_kb << 10), cpu_pm / 10, cpu_pm % 10 }),
        .have = sel_have,
        .up = sel_up,
        .name = try a.dupe(u8, sel_name),
        .window = try a.dupe(u8, sel_window),
    });
}

const max_cores = 64;
const history_len = 60;
/// The previous `sys-stats` reading, for the rates, and the histories
/// (permille, newest last) the charts draw.
var stat_prev_now: u64 = 0;
var stat_prev_busy: [max_cores]u64 = @splat(0);
var stat_cpu_hist: [history_len]u16 = @splat(0);
var stat_mem_hist: [history_len]u16 = @splat(0);
var stat_hist_len: usize = 0;
var stat_announced = false;

fn pushHistory(hist: *[history_len]u16, v: u16) void {
    std.mem.copyForwards(u16, hist[0 .. history_len - 1], hist[1..history_len]);
    hist[history_len - 1] = v;
}

fn historyValue(a: std.mem.Allocator, hist: *const [history_len]u16) mshl.Error!Value {
    const n = stat_hist_len;
    const vals = try a.alloc(Value, n);
    for (vals, hist[history_len - n ..]) |*v, s| v.* = .{ .int = s };
    return .{ .list = vals };
}

/// The machine: `{ total_mb, used_mb, free_mb, cores, uptime_s, cpu_pm,
/// cores_pm, cpu_history, mem_history, cpu_text, mem_text, machine_text }`.
/// Loads are permille of one core over the interval since the previous
/// call (the first call has no interval and reports zero).
fn sysStats(it: *mshl.Interp) mshl.Error!Value {
    const a = it.arena;
    const sh = usys.shmCreate(1);
    if (sh.err != .ok) return it.fail("sys-stats: out of shared memory", .{});
    defer _ = usys.capDrop(sh.data[0]);
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return it.fail("sys-stats: cannot map the buffer", .{});
    defer _ = usys.shmUnmap(m.data[0]);
    const words: [*]const u64 = @ptrFromInt(m.data[0]);
    const n = switch (usys.callTyped(shared.InitRequest, shared.InitReply, init_chan, .stats, sh.data[0])) {
        .ok => |rep| switch (rep) {
            .stats => |s| s.n,
            else => return it.fail("sys-stats: bad reply from init", .{}),
        },
        .err => return it.fail("sys-stats: init unreachable", .{}),
    };
    const S = shared.SysStats;
    if (n < S.head_words) return it.fail("sys-stats: the machine did not answer", .{});
    const free = words[S.free_bytes];
    const total = words[S.total_bytes];
    const cores: usize = @intCast(@min(words[S.cores], @min(max_cores, n - S.head_words)));
    const now = words[S.now_cycles];
    // Per-core load over the interval; the machine's is their mean.
    const cores_pm = try a.alloc(Value, cores);
    var sum: u64 = 0;
    for (0..cores) |i| {
        const busy = words[S.head_words + i];
        var pm: u64 = 0;
        if (stat_prev_now != 0 and now > stat_prev_now and busy >= stat_prev_busy[i]) pm = @min((busy - stat_prev_busy[i]) * 1000 / (now - stat_prev_now), 1000);
        stat_prev_busy[i] = busy;
        cores_pm[i] = .{ .int = @intCast(pm) };
        sum += pm;
    }
    stat_prev_now = now;
    const cpu_pm: u64 = if (cores > 0) sum / cores else 0;
    const used = total -| free;
    const mem_pm: u64 = if (total > 0) used * 1000 / total else 0;
    pushHistory(&stat_cpu_hist, @intCast(cpu_pm));
    pushHistory(&stat_mem_hist, @intCast(mem_pm));
    if (stat_hist_len < history_len) stat_hist_len += 1;
    const uptime_s = words[S.uptime_ticks] * usys.tick_ms / 1000;
    if (!stat_announced and log_h != 0) {
        stat_announced = true;
        var l: [80]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&l, "activity: machine cores={d} mem={f}", .{ cores, shared.sizes.fmt(total) }) catch "activity: machine");
    }
    return try mshl.toValue(a, .{
        .total_mb = @as(i64, @intCast(total >> 20)),
        .used_mb = @as(i64, @intCast(used >> 20)),
        .free_mb = @as(i64, @intCast(free >> 20)),
        .cores = @as(i64, @intCast(cores)),
        .uptime_s = @as(i64, @intCast(uptime_s)),
        .cpu_pm = @as(i64, @intCast(cpu_pm)),
        .cores_pm = Value{ .list = cores_pm },
        .cpu_history = try historyValue(a, &stat_cpu_hist),
        .mem_history = try historyValue(a, &stat_mem_hist),
        .cpu_text = try std.fmt.allocPrint(a, "{d}.{d}%", .{ cpu_pm / 10, cpu_pm % 10 }),
        .mem_text = try std.fmt.allocPrint(a, "{s} / {s}", .{ try shared.sizes.alloc(a, used), try shared.sizes.alloc(a, total) }),
        .machine_text = try std.fmt.allocPrint(a, "{d} cores \u{00b7} up {d}h {d:0>2}m {d:0>2}s", .{ cores, uptime_s / 3600, (uptime_s / 60) % 60, uptime_s % 60 }),
    });
}

// ------------------------------------------------------------- the log
// The machine log for the Console app: the kernel's ring, pulled with
// `log_read` on every call (unless paused) into a ring of our own keyed
// by the same offsets, scanned into rows — time, source, message —
// oldest first, filtered by substring, the newest `max_log_rows` kept. A
// row's id is the line's offset, so a selection survives arrivals.
const log_text_size = 64 << 10;
const max_log_rows = 400;
const log_cell_max = 200;
var log_text: [log_text_size]u8 = undefined;
var log_head: u64 = 0; // the offset after the last byte held
var log_first: u64 = 0; // the offset of the first whole line held
var log_gap = false; // the kernel dropped lines we never saw
var log_started = false;
var log_last_filter: [64]u8 = undefined;
var log_last_filter_len: usize = 0;
var log_last_paused = false;
var log_pull: [2048]u8 = undefined;

fn logPull() void {
    var guard: usize = 0;
    while (guard < 64) : (guard += 1) {
        const r = usys.logRead(introspect, log_head, &log_pull) orelse return;
        if (r.n == 0) return;
        if (r.start > log_head) {
            // The ring moved past us: what we hold is stale, start over.
            log_gap = log_started;
            log_first = r.start;
            log_head = r.start;
        }
        for (log_pull[0..r.n]) |c| {
            log_text[log_head % log_text_size] = c;
            log_head += 1;
        }
        if (log_head - log_first > log_text_size) {
            // Our ring is smaller than the kernel's: drop whole lines.
            var f = log_head - log_text_size;
            while (f < log_head and log_text[f % log_text_size] != '\n') f += 1;
            log_first = @min(f + 1, log_head);
        }
        if (r.start + r.n >= r.head) return;
    }
}

const LogLine = struct { off: u64, len: usize };

fn logLineAt(off: u64, buf: []u8) []const u8 {
    var n: usize = 0;
    while (off + n < log_head and n < buf.len) : (n += 1) {
        const c = log_text[(off + n) % log_text_size];
        if (c == '\n') break;
        buf[n] = c;
    }
    return buf[0..n];
}

/// A line's parts: `stamp [source] message` — the kernel's own lines tag
/// a level (`[info ]`) and show as source `kernel`.
const LogParts = struct { time: []const u8, source: []const u8, message: []const u8 };
fn logParse(line: []const u8) LogParts {
    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return .{ .time = "", .source = "", .message = line };
    const rest = line[sp + 1 ..];
    if (rest.len < 2 or rest[0] != '[') return .{ .time = line[0..sp], .source = "", .message = rest };
    const rb = std.mem.indexOfScalar(u8, rest, ']') orelse return .{ .time = line[0..sp], .source = "", .message = rest };
    var source = std.mem.trim(u8, rest[1..rb], " ");
    if (std.mem.eql(u8, source, "info") or std.mem.eql(u8, source, "warn") or std.mem.eql(u8, source, "error") or std.mem.eql(u8, source, "debug")) source = "kernel";
    var message = rest[rb + 1 ..];
    if (message.len > 0 and message[0] == ' ') message = message[1..];
    return .{ .time = line[0..sp], .source = source, .message = message };
}

/// `log-rows FILTER PAUSED`: the log as list rows, newest last.
fn logRows(it: *mshl.Interp, filter: []const u8, paused: bool) mshl.Error!Value {
    const a = it.arena;
    if (introspect == 0) {
        if (!log_started and log_h != 0) _ = usys.warn(log_h, "console: unavailable (no introspect grant)");
        log_started = true;
        return try mshl.toValue(a, .{ .rows = Value{ .list = &.{} }, .available = false, .total = @as(i64, 0), .shown = @as(i64, 0), .summary = "" }); // the table's placeholder says why
    }
    if (!paused) logPull();
    // Scan every whole line held, keeping the newest matches.
    var kept: [max_log_rows]LogLine = undefined;
    var nkept: usize = 0;
    var next: usize = 0; // ring index into kept
    var total: usize = 0;
    var matched: usize = 0;
    var off = log_first;
    var lb: [1024]u8 = undefined;
    while (off < log_head) {
        const line = logLineAt(off, &lb);
        const len = line.len;
        const eol = off + len + 1;
        if (eol > log_head) break; // a partial last line: not yet
        total += 1;
        if (filter.len == 0 or std.mem.indexOf(u8, line, filter) != null) {
            matched += 1;
            kept[next] = .{ .off = off, .len = len };
            next = (next + 1) % max_log_rows;
            if (nkept < max_log_rows) nkept += 1;
        }
        off = eol;
    }
    const rows = try a.alloc(Value, nkept);
    const start = if (nkept < max_log_rows) 0 else next;
    for (0..nkept) |i| {
        const l = kept[(start + i) % max_log_rows];
        const line = try a.dupe(u8, logLineAt(l.off, &lb));
        const p = logParse(line);
        const cells = try a.alloc(Value, 3);
        cells[0] = .{ .str = p.time };
        cells[1] = .{ .str = p.source };
        cells[2] = .{ .str = p.message[0..@min(p.message.len, log_cell_max)] };
        rows[i] = try mshl.toValue(a, .{
            .id = try std.fmt.allocPrint(a, "{d}", .{l.off}),
            .cells = Value{ .list = cells },
            .text = line,
        });
    }
    // Announce what changed — once per change, never per tick: a line
    // logged here is itself a line, and a per-tick note would never end.
    if (log_h != 0) {
        var lbuf: [160]u8 = undefined;
        const filter_changed = !std.mem.eql(u8, log_last_filter[0..log_last_filter_len], filter);
        if (!log_started) {
            _ = usys.log(log_h, std.fmt.bufPrint(&lbuf, "console: up total={d} shown={d}", .{ total, nkept }) catch "console: up");
        } else if (filter_changed) {
            _ = usys.log(log_h, std.fmt.bufPrint(&lbuf, "console: filter '{s}' matched={d} shown={d} total={d}", .{ filter, matched, nkept, total }) catch "console: filter");
        }
        if (log_started and paused != log_last_paused) _ = usys.log(log_h, if (paused) "console: paused" else "console: resumed");
    }
    log_started = true;
    log_last_paused = paused;
    log_last_filter_len = @min(filter.len, log_last_filter.len);
    @memcpy(log_last_filter[0..log_last_filter_len], filter[0..log_last_filter_len]);
    var sb: [128]u8 = undefined;
    const summary = try a.dupe(u8, std.fmt.bufPrint(&sb, "{d} of {d} lines{s}{s}", .{ nkept, total, if (matched > nkept) " (the oldest matches are past the window)" else "", if (log_gap) "; older lines were lost to the ring" else "" }) catch "");
    return try mshl.toValue(a, .{
        .rows = Value{ .list = rows },
        .available = true,
        .total = @as(i64, @intCast(total)),
        .shown = @as(i64, @intCast(nkept)),
        .summary = summary,
    });
}

const max_domain_rows = 256;
const DomainSort = enum { name, id, state, cpu, mem, kobj, threads };
var dom_buf: [max_domain_rows * shared.DomainRec.size]u8 = undefined;
/// The previous reading of each domain's lifetime CPU, by id, for rates.
var dom_prev: [max_domain_rows]struct { id: u32, total: u64 } = undefined;
var dom_nprev: usize = 0;
var dom_prev_now: u64 = 0;
var dom_announced = false;
/// The working arrays of one table build, static rather than on the
/// stack: 256 domains' records and orderings are ~30 KB, more than the
/// interpreter leaves a host command (a data abort at the stack's end).
var dom_recs: [max_domain_rows]shared.DomainRec = undefined;
var dom_pm: [max_domain_rows]u64 = undefined;
var dom_order: [max_domain_rows]usize = undefined;
var dom_depth: [max_domain_rows]usize = undefined;
var dom_by_name: [max_domain_rows]usize = undefined;
var dom_placed: [max_domain_rows]bool = undefined;
var dom_stack: [max_domain_rows]usize = undefined;

fn domainPrev(id: u32) ?u64 {
    for (dom_prev[0..dom_nprev]) |p| if (p.id == id) return p.total;
    return null;
}

/// The machine's ledger as list rows `{ id, cells }`: a tree (children
/// under their parent, indented) when sorted by name, flat otherwise.
fn domainRows(it: *mshl.Interp, sort_name: []const u8) mshl.Error!Value {
    const a = it.arena;
    const sort = std.meta.stringToEnum(DomainSort, sort_name) orelse .name;
    const unavailable = try mshl.toValue(a, .{ .rows = Value{ .list = &.{} }, .available = false, .summary = "" });
    if (introspect == 0) {
        if (!dom_announced and log_h != 0) {
            dom_announced = true;
            _ = usys.warn(log_h, "activity: system unavailable (no introspect grant)");
        }
        return unavailable;
    }
    const r = usys.domainList(introspect, &dom_buf);
    if (r.err != .ok) return unavailable;
    const n: usize = @intCast(@min(r.data[0], max_domain_rows));
    const recs = &dom_recs;
    for (0..n) |i| recs[i] = shared.DomainRec.decode(dom_buf[i * shared.DomainRec.size ..][0..shared.DomainRec.size]);
    // Rates since the previous call, by domain id.
    const now = usys.cycles();
    const pm = &dom_pm;
    @memset(pm, 0);
    for (0..n) |i| {
        if (domainPrev(recs[i].id)) |prev| {
            if (dom_prev_now != 0 and now > dom_prev_now and recs[i].cpu_total >= prev) pm[i] = (recs[i].cpu_total - prev) * 1000 / (now - dom_prev_now);
        }
    }
    dom_nprev = n;
    for (0..n) |i| dom_prev[i] = .{ .id = recs[i].id, .total = recs[i].cpu_total };
    dom_prev_now = now;
    // The order: a tree by name (depth-first, siblings by name), or flat
    // by the column asked for, descending, ties by name.
    const order = &dom_order;
    const depth = &dom_depth;
    @memset(depth, 0);
    var count: usize = 0;
    const Ctx = struct {
        recs: []const shared.DomainRec,
        pm: []const u64,
        sort: DomainSort,
        fn key(ctx: @This(), i: usize) u64 {
            const rec = &ctx.recs[i];
            return switch (ctx.sort) {
                .name => 0,
                .id => std.math.maxInt(u32) - @as(u64, rec.id),
                .state => @intFromBool(rec.state == .alive),
                .cpu => ctx.pm[i],
                .mem => rec.user_kb >> 32,
                .kobj => rec.kobj_kb >> 32,
                .threads => rec.threads,
            };
        }
        fn less(ctx: @This(), x: usize, y: usize) bool {
            const kx = ctx.key(x);
            const ky = ctx.key(y);
            if (kx != ky) return kx > ky;
            return std.ascii.lessThanIgnoreCase(ctx.recs[x].nameSlice(), ctx.recs[y].nameSlice());
        }
    };
    const ctx = Ctx{ .recs = recs[0..n], .pm = pm[0..n], .sort = sort };
    if (sort == .name) {
        // Roots first (a parent nobody lists is a root too), then each
        // node's children right after it.
        const by_name = &dom_by_name;
        for (0..n) |i| by_name[i] = i;
        std.mem.sort(usize, by_name[0..n], ctx, Ctx.less);
        const placed = &dom_placed;
        @memset(placed, false);
        const stack = &dom_stack;
        var sp: usize = 0;
        for (by_name[0..n]) |root| {
            var is_root = recs[root].parent == 0;
            if (!is_root) {
                is_root = true;
                for (0..n) |j| if (recs[j].id == recs[root].parent) {
                    is_root = false;
                };
            }
            if (!is_root or placed[root]) continue;
            stack[sp] = root;
            sp += 1;
            while (sp > 0) {
                sp -= 1;
                const i = stack[sp];
                if (placed[i]) continue;
                placed[i] = true;
                order[count] = i;
                count += 1;
                // Children, pushed in reverse name order so the first pops first.
                var k = n;
                while (k > 0) : (k -= 1) {
                    const c = by_name[k - 1];
                    if (!placed[c] and recs[c].parent == recs[i].id and recs[c].id != recs[i].id) {
                        depth[c] = depth[i] + 1;
                        stack[sp] = c;
                        sp += 1;
                    }
                }
            }
        }
        for (by_name[0..n]) |i| if (!placed[i]) {
            order[count] = i;
            count += 1;
        };
    } else {
        for (0..n) |i| order[i] = i;
        std.mem.sort(usize, order[0..n], ctx, Ctx.less);
        count = n;
    }
    const rows = try a.alloc(Value, count);
    var alive: usize = 0;
    var mem_kb: u64 = 0;
    for (order[0..count], 0..) |i, ri| {
        const rec = &recs[i];
        if (rec.state == .alive) alive += 1;
        mem_kb += rec.user_kb >> 32;
        const cells = try a.alloc(Value, 7);
        const indent = "                ";
        cells[0] = .{ .str = try std.fmt.allocPrint(a, "{s}{s}", .{ indent[0..@min(depth[i] * 2, indent.len)], rec.nameSlice() }) };
        cells[1] = .{ .str = try std.fmt.allocPrint(a, "{d}", .{rec.id}) };
        cells[2] = .{ .str = switch (rec.state) {
            .alive => "Alive",
            .dying => "Dying",
            .dead => "Dead",
        } };
        cells[3] = .{ .str = try std.fmt.allocPrint(a, "{d}.{d}%", .{ pm[i] / 10, pm[i] % 10 }) };
        const used = rec.user_kb >> 32;
        cells[4] = .{ .str = try std.fmt.allocPrint(a, "{f} / {f}", .{ shared.sizes.fmt(used << 10), shared.sizes.fmt((rec.user_kb & 0xffff_ffff) << 10) }) };
        cells[5] = .{ .str = try std.fmt.allocPrint(a, "{f} / {f}", .{ shared.sizes.fmt((rec.kobj_kb >> 32) << 10), shared.sizes.fmt((rec.kobj_kb & 0xffff_ffff) << 10) }) };
        cells[6] = .{ .str = try std.fmt.allocPrint(a, "{d}", .{rec.threads}) };
        rows[ri] = try mshl.toValue(a, .{
            .id = try std.fmt.allocPrint(a, "{d}", .{rec.id}),
            .cells = Value{ .list = cells },
        });
    }
    if (!dom_announced and log_h != 0) {
        dom_announced = true;
        var l: [64]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&l, "activity: system domains={d}", .{count}) catch "activity: system");
    }
    return try mshl.toValue(a, .{
        .rows = Value{ .list = rows },
        .available = true,
        .summary = try std.fmt.allocPrint(a, "{d} domains, {d} alive \u{00b7} {f} in use \u{00b7} every domain on this machine (administrator view)", .{ count, alive, shared.sizes.fmt(mem_kb << 10) }),
    });
}

/// Log what changed: the row order when it did (one line per row), and
/// each unit whose running flag flipped since the table was last built.
fn noteRows(recs: []const shared.UnitRec, order: []const usize, order_hash: u64) void {
    if (log_h == 0) return;
    var l: [64]u8 = undefined;
    if (order_hash != rows_order_hash) {
        rows_order_hash = order_hash;
        for (order, 0..) |i, ri| _ = usys.log(log_h, std.fmt.bufPrint(&l, "activity: row {d} {s}", .{ ri, recs[i].nameSlice() }) catch continue);
    }
    for (recs) |*r| {
        const up = r.up != 0;
        var found = false;
        for (rows_seen[0..rows_nseen]) |*s| {
            if (!std.mem.eql(u8, std.mem.sliceTo(&s.name, 0), r.nameSlice())) continue;
            found = true;
            if (s.up != up) {
                s.up = up;
                _ = usys.log(log_h, std.fmt.bufPrint(&l, "activity: {s} running={}", .{ r.nameSlice(), up }) catch continue);
            }
        }
        if (!found and rows_nseen < max_unit_rows) {
            rows_seen[rows_nseen] = .{ .name = r.name, .up = up };
            rows_nseen += 1;
        }
    }
}

/// Whether init currently has `name` up (its domain alive). Asks init for
/// its unit list (the same request `svc` renders) and reads that unit's
/// `up` bit — init reports a unit whose domain has died as down, so this is
/// the honest "is the app still running" the dock needs. Any error (no
/// buffer, init unreachable, the unit unknown) reads as down.
fn unitUp(name: []const u8) bool {
    return unitUpOn(init_chan, name);
}

fn unitUpOn(chan: u64, name: []const u8) bool {
    if (chan == 0) return false;
    // Two pages: the machine's init has more units than one page of
    // records holds (105 on 2026-09-18), and a unit past the page looked
    // down for ever.
    const sh = usys.shmCreate(2);
    if (sh.err != .ok) return false;
    defer _ = usys.capDrop(sh.data[0]);
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return false;
    defer _ = usys.shmUnmap(m.data[0]);
    const buf: [*]u8 = @ptrFromInt(m.data[0]);
    const n = switch (usys.callTyped(shared.InitRequest, shared.InitReply, chan, .list, sh.data[0])) {
        .ok => |rep| switch (rep) {
            .listed => |l| l.n,
            else => return false,
        },
        .err => return false,
    };
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const rec = shared.UnitRec.decode(buf[i * shared.UnitRec.size ..][0..shared.UnitRec.size]);
        var nlen: usize = 0;
        while (nlen < 16 and rec.name[nlen] != 0) nlen += 1;
        if (std.mem.eql(u8, rec.name[0..nlen], name)) return rec.up != 0;
    }
    return false;
}

/// Start a unit of the machine's through its init, or stop one: what the
/// Nodes app does to a guest node's VMM. Each logs its outcome.
fn machineLaunch(it: *mshl.Interp, name: []const u8) mshl.Error!Value {
    if (machine_init == 0) return try errResult(it, "no machine init");
    const w = shared.strToWords(name);
    const ok = switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, machine_init, .{ .connect_named = .{ .a = w[0], .b = w[1] } }, 0)) {
        .ok => |ok| blk: {
            if (ok.cap != 0) _ = usys.capDrop(ok.cap);
            break :blk ok.rep == .connected;
        },
        .err => false,
    };
    var l: [64]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&l, "machine: launch {s} ok={}", .{ name, ok }) catch "machine: launch");
    return if (ok) try okResult(it, .{ .str = try it.arena.dupe(u8, name) }) else try errResult(it, "refused");
}

fn machineStop(name: []const u8) bool {
    if (machine_init == 0) return false;
    const w = shared.strToWords(name);
    const ok = switch (usys.callTyped(shared.InitRequest, shared.InitReply, machine_init, .{ .stop_named = .{ .a = w[0], .b = w[1] } }, 0)) {
        .ok => |r| r == .stopped,
        .err => false,
    };
    var l: [64]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&l, "machine: stop {s} ok={}", .{ name, ok }) catch "machine: stop");
    return ok;
}

const install_result = mshl.resultShape(.any, .string);

/// `confirm TEXT`: show the text and ask the person at the console yes
/// or no. The text goes with the question because a command's other
/// output is shown only when its line is done, which is after the
/// answer. A program with no one to ask (a script run as a unit) is
/// answered no.
pub var ask: ?*const fn (question: []const u8) bool = null;

/// `note TEXT`: a line for the person watching, shown now. A command's
/// result is shown when its line is done; a command that takes a while
/// says what it is doing with this. A program with no console writes
/// the line to its log.
pub var tell: ?*const fn (line: []const u8) void = null;

/// `sysinstall`: what the machine's installer unit would do (a record:
/// the target's size, whether it has a table now, how much is copied).
/// `sysinstall N`: do it, N being the target's size in MB as that
/// record's `confirm` gives it — overwriting the target is consented to
/// by naming it. Returns when the installation is done or has failed;
/// the installer logs its own progress.
///
/// The installer is a unit (`sysinstall`) holding the two disks; this
/// command holds neither. It reaches the unit through init, so it works
/// only where the caller's init is the machine's and the machine has
/// such a unit.
fn sysInstall(it: *mshl.Interp, confirm: ?i64) mshl.Error!Value {
    const w = shared.strToWords("sysinstall");
    const chan = switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, init_chan, .{ .connect_named = .{ .a = w[0], .b = w[1] } }, 0)) {
        .ok => |ok| if (ok.rep == .connected and ok.cap != 0) ok.cap else return try errResult(it, "no installer here: init has no sysinstall unit, or it could not be started (are both disks present?)"),
        .err => return try errResult(it, "init did not answer"),
    };
    var sv: Service = .{ .used = true, .chan = chan };
    defer {
        if (sv.attached) _ = usys.shmUnmap(@intFromPtr(sv.buf));
        if (sv.shm != 0) _ = usys.capDrop(sv.shm);
        _ = usys.capDrop(chan);
    }
    const n = confirm orelse {
        const rep = installerCall(&sv, "plan") orelse return try errResult(it, "the installer vanished");
        return try replyToValue(it, sv.buf, sv.buf_len, rep);
    };
    var text: [40]u8 = undefined;
    var rep = installerCall(&sv, std.fmt.bufPrint(&text, "begin {d}", .{n}) catch "begin 0") orelse return try errResult(it, "the installer vanished");
    while (rep == .value and std.mem.indexOf(u8, sv.buf[0..@min(rep.value.len, sv.buf_len)], "\"copying\"") != null) {
        rep = installerCall(&sv, "step") orelse return try errResult(it, "the installer vanished part way; the target has no partition table");
    }
    return try replyToValue(it, sv.buf, sv.buf_len, rep);
}

const UpdateAsk = union(enum) { digest: []const u8, check, apply };

/// `update-apply DIR`: hand the update service a read-only view of
/// DIR and ask it to apply the manifest there (`manifest.msh`, and the
/// files it names beside it). `update-digest DIR FILE`: the size and
/// SHA-256 of a file there, as that service reads it. `update-verify
/// DIR`: whether the manifest there is one the service would take (its
/// signature, its board), with nothing written: what an update is and
/// who vouches for it, for a person to be shown before they are asked.
///
/// These are the low half of updating: getting the files into DIR is
/// someone else's work (the `update` command's, over the network), and
/// deciding whether they are an update is the service's, which trusts
/// nothing this command says. All this command holds is a filesystem
/// view; the boot partition is the service's alone.
/// Whose unit the update service is: the machine's init. A program
/// started by that init asks its own; an application in a session
/// asks the machine's, which only an administrator's session is
/// handed (`sysinit`), and anyone else's asks the session's init,
/// which has no such unit and says so.
fn updateInit() u64 {
    return if (machine_init != 0) machine_init else init_chan;
}

const build_result = mshl.resultShape(.string, .string);

/// One partition of a disk, as `disks` lists it. `kind`: what the
/// table says it is for. Sizes and places are bytes.
pub const Partition = struct { slot: i64, kind: enum { boot, moss, other }, start: i64, size: i64 };
/// One disk. `name` is the unit that drives it (`nvme`, `sd`, `blk`);
/// `table` is whether it has a partition table at all.
pub const Disk = struct { name: []const u8, size: i64, table: bool, parts: []const Partition };
const disks_result = mshl.resultShape(mshl.shapeOf([]const Disk), .{ .word = "denied" });

/// `unit-grants`: what each unit of this program's init was granted
/// and given, a record to a unit, as the init itself tells it.
fn unitGrants(it: *mshl.Interp) mshl.Error!Value {
    if (init_chan == 0) return it.fail("unit-grants: this program cannot reach init", .{});
    const a = it.arena;
    const sh = usys.shmCreate(1);
    if (sh.err != .ok) return it.fail("unit-grants: out of shared memory", .{});
    defer _ = usys.capDrop(sh.data[0]);
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return it.fail("unit-grants: cannot map the buffer", .{});
    defer _ = usys.shmUnmap(m.data[0]);
    const text: [*]const u8 = @ptrFromInt(m.data[0]);
    var all: std.ArrayList(Value) = .empty;
    var index: u64 = 0;
    while (index < 256) : (index += 1) {
        const n = switch (usys.callTyped(shared.InitRequest, shared.InitReply, init_chan, .{ .unit_grants = .{ .index = index } }, sh.data[0])) {
            .ok => |rep| switch (rep) {
                .listed => |l| l.n,
                else => break,
            },
            .err => break,
        };
        try all.append(a, it.parseData(try a.dupe(u8, text[0..@intCast(@min(n, 4096))])) catch continue);
    }
    return .{ .list = all.items };
}

/// `disks`: the machine's disks and how each is divided, from the
/// machine's init, which only an administrator's program can ask.
fn disks(it: *mshl.Interp) mshl.Error!Value {
    const init = updateInit();
    if (init == 0) return try it.mkResult(false, .{ .str = "denied" });
    var all: std.ArrayList(Disk) = .empty;
    var d: u64 = 0;
    while (d < 16) : (d += 1) {
        const whole = switch (usys.callTyped(shared.InitRequest, shared.InitReply, init, .{ .disk_info = .{ .disk = d, .slot = shared.disk_whole } }, 0)) {
            .ok => |rep| switch (rep) {
                .disk => |x| x,
                // Past the last disk; or, at the first, an init that
                // will not say (a session's own).
                .failed => |f| if (d == 0 and f.err == @intFromEnum(shared.Errno.denied)) return try it.mkResult(false, .{ .str = "denied" }) else break,
                else => break,
            },
            .err => break,
        };
        var nbuf: [24]u8 = undefined;
        const name = try it.arena.dupe(u8, shared.wordsToStr(&nbuf, .{ whole.a, whole.b, 0 }));
        var parts: std.ArrayList(Partition) = .empty;
        var has_table = false;
        var slot: u64 = 0;
        while (slot < 128) : (slot += 1) {
            switch (usys.callTyped(shared.InitRequest, shared.InitReply, init, .{ .disk_info = .{ .disk = d, .slot = slot } }, 0)) {
                .ok => |rep| switch (rep) {
                    .part => |p| {
                        has_table = true;
                        try parts.append(it.arena, .{ .slot = @intCast(slot), .kind = switch (p.kind) {
                            1 => .boot,
                            2 => .moss,
                            else => .other,
                        }, .start = @intCast(p.first * 512), .size = @intCast(p.sectors * 512) });
                    },
                    else => {},
                },
                .err => break,
            }
        }
        try all.append(it.arena, .{ .name = name, .size = @intCast(whole.sectors * 512), .table = has_table, .parts = parts.items });
    }
    return try it.mkResult(true, try mshl.toValue(it.arena, @as([]const Disk, all.items)));
}
/// What is running, for a program that cannot read the system volume:
/// the text of `conf/build.msh` in the boot archive, from a host that
/// holds the archive.
pub var build_text: ?*const fn () ?[]const u8 = null;

fn sysUpdate(it: *mshl.Interp, dir: []const u8, ask_for: UpdateAsk) mshl.Error!Value {
    if (fs_chan == 0) return try errResult(it, "this program has no filesystem to hand a directory from");
    if (dir.len == 0 or dir.len > 200) return try errResult(it, "a directory's path expected");
    const w = shared.strToWords("sysupdate");
    const chan = switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, updateInit(), .{ .connect_named = .{ .a = w[0], .b = w[1] } }, 0)) {
        .ok => |ok| if (ok.rep == .connected and ok.cap != 0) ok.cap else return try errResult(it, "no update service here: init has no sysupdate unit, or the system was not started from a disk with a boot partition"),
        .err => return try errResult(it, "init did not answer"),
    };
    var sv: Service = .{ .used = true, .chan = chan };
    defer {
        if (sv.attached) _ = usys.shmUnmap(@intFromPtr(sv.buf));
        if (sv.shm != 0) _ = usys.capDrop(sv.shm);
        _ = usys.capDrop(chan);
    }
    const dir_view = fsc.fsDerive(fs_chan, fs_buf, dir, true) orelse return try errResult(it, "no such directory");
    const handed = switch (usys.callTyped(shared.WorkReq, shared.WorkResp, chan, .attach_view, dir_view)) {
        .ok => |rep| rep == .ok,
        .err => false,
    };
    _ = usys.capDrop(dir_view);
    if (!handed) return try errResult(it, "the update service did not take the directory");
    var text: [80]u8 = undefined;
    const req = switch (ask_for) {
        .digest => |f| std.fmt.bufPrint(&text, "digest {s}", .{f}) catch return try errResult(it, "the file's name is too long"),
        .check => "check",
        .apply => "apply",
    };
    const rep = installerCall(&sv, req) orelse return try errResult(it, "the update service vanished; the boot partition has the old file or the new one, whole");
    return try replyToValue(it, sv.buf, sv.buf_len, rep);
}

/// `boot-flags`: the flags in the boot's arguments, as the update
/// service reads them from the boot partition: `{ standing, next,
/// pending }`. `boot-flags-set FLAGS`: the flags of every boot from the
/// next. `boot-flags-next FLAGS`: the flags of the next boot only, the
/// standing ones back after it. A flag is `quiet` or `debug=NAMES`;
/// which words are flags, and that the rest of the line is not
/// touched, is the service's to decide (lib/bootflags.zig): this
/// command carries the words and the answer.
fn bootFlags(it: *mshl.Interp, verb: []const u8, flags: []const u8) mshl.Error!Value {
    const w = shared.strToWords("sysupdate");
    const chan = switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, updateInit(), .{ .connect_named = .{ .a = w[0], .b = w[1] } }, 0)) {
        .ok => |ok| if (ok.rep == .connected and ok.cap != 0) ok.cap else return try errResult(it, "no update service here: init has no sysupdate unit, or the system was not started from a disk with a boot partition"),
        .err => return try errResult(it, "init did not answer"),
    };
    var sv: Service = .{ .used = true, .chan = chan };
    defer {
        if (sv.attached) _ = usys.shmUnmap(@intFromPtr(sv.buf));
        if (sv.shm != 0) _ = usys.capDrop(sv.shm);
        _ = usys.capDrop(chan);
    }
    var text: [120]u8 = undefined;
    const req = std.fmt.bufPrint(&text, "{s} {s}", .{ verb, flags }) catch return try errResult(it, "the flags are too long");
    const rep = installerCall(&sv, req) orelse return try errResult(it, "the update service vanished; the boot's arguments are the old ones or the new, whole");
    return try replyToValue(it, sv.buf, sv.buf_len, rep);
}

fn installerCall(sv: *Service, req: []const u8) ?shared.WorkResp {
    if (!ensureServiceBuf(sv)) return null;
    @memcpy(sv.buf[0..req.len], req);
    return switch (usys.callTyped(shared.WorkReq, shared.WorkResp, sv.chan, .{ .call = .{ .len = req.len } }, 0)) {
        .ok => |rep| rep,
        .err => null,
    };
}

/// Dial a durable service unit through init: init starts it (or restarts
/// a stopped one) and supervises it, and hands back a channel we wrap as
/// a callable `service` handle. The service outlives us — it is init's.
fn dialService(it: *mshl.Interp, name: []const u8) mshl.Error!Value {
    const w = shared.strToWords(name);
    return switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, init_chan, .{ .connect_named = .{ .a = w[0], .b = w[1] } }, 0)) {
        .ok => |ok| switch (ok.rep) {
            .connected => blk: {
                if (ok.cap == 0) break :blk try errResult(it, "init handed back no channel");
                break :blk try newServiceHandle(it, ok.cap);
            },
            .failed => try errResult(it, "refused"),
            else => try errResult(it, "init gave an unexpected reply"),
        },
        .err => try errResult(it, "init did not answer"),
    };
}

/// Start (or restart) a unit through init and let go — fire-and-forget,
/// unlike `dial`, which keeps a callable handle. The desktop dock launches
/// GUI app units this way: init starts the unit, the unit's own
/// `{ tag: display, session: true }` give opens its surface on the
/// compositor, and the dock never needs to talk to it. The returned
/// channel is dropped (init supervises the unit; it is not ours). Returns
/// the unit name on success.
fn launchUnit(it: *mshl.Interp, name: []const u8) mshl.Error!Value {
    const w = shared.strToWords(name);
    return switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, init_chan, .{ .connect_named = .{ .a = w[0], .b = w[1] } }, 0)) {
        .ok => |ok| switch (ok.rep) {
            .connected => blk: {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                break :blk try okResult(it, .{ .str = try it.arena.dupe(u8, name) });
            },
            .failed => try errResult(it, "refused"),
            else => try errResult(it, "init gave an unexpected reply"),
        },
        .err => try errResult(it, "init did not answer"),
    };
}

// ---------------------------------------------------------- commands

fn errResult(it: *mshl.Interp, msg: []const u8) mshl.Error!Value {
    return it.mkResult(false, .{ .str = msg });
}
fn okResult(it: *mshl.Interp, v: Value) mshl.Error!Value {
    return it.mkResult(true, v);
}

const worker_kind: Shape = .{ .kind = "worker" };
const service_kind: Shape = .{ .kind = "service" };
const worker_result = mshl.resultShape(worker_kind, .string);
const service_result = mshl.resultShape(service_kind, .string);
const callable_kind: Shape = .{ .one_of = &.{ worker_kind, service_kind } };
const call_result = mshl.resultShape(.any, .string);
const listener_kind: Shape = .{ .kind = "listener" };
const serve_result = mshl.resultShape(.int, .string);
const signal_kind: Shape = .{ .kind = "signal" };
const signal_result = mshl.resultShape(signal_kind, .string);
const publishable_kind: Shape = .{ .one_of = &.{ worker_kind, signal_kind } };
const rows_result = mshl.resultShape(.list, .string);

// -------------------------------------------------- remote browse
//
// The file explorer's Network sidebar lists live fabric members
// (`net-rows`) and browses a chosen node's files (`browse-rows`), reusing
// the per-node `browse` service (a durable mshl unit that answers a call
// carrying a `path` with that folder's fs-rows). Both build their rows in
// the interpreter arena, so a GUI can hold them across renders — the same
// contract fs-rows keeps for local rows; a `map`-built list would not
// survive the interpreter's per-render reclaim. The dialed browse service
// is cached by node, so re-listing on navigation costs one call, not a
// fresh dial each render.
var browse_node: u64 = 0; // the node the cached browse service reaches; 0 = none
var browse_conn: Conn = 0; // its service slot id; 0 = none

/// The browse service for `node`, dialing (and caching) it on first use or
/// when the node changes. null when there is no fabric or the node is
/// unreachable.
fn browseServiceFor(node: u64) ?*Service {
    if (fab_chan == 0 or node == 0) return null;
    if (browse_node == node) {
        if (svcSlot(browse_conn)) |sv| return sv; // still connected to this node
    }
    if (browse_conn != 0) closeService(browse_conn);
    browse_conn = 0;
    browse_node = 0;
    const w = shared.strToWords("browse");
    const cap = switch (usys.callTypedCap(shared.FabReq, shared.FabResp, fab_chan, .{ .remote_connect = .{ .node = node, .a = w[0], .b = w[1] } }, 0)) {
        .ok => |ok| switch (ok.rep) {
            .found => ok.cap,
            else => return null,
        },
        .err => return null,
    };
    if (cap == 0) return null;
    var idx: usize = 0;
    while (idx < max_services and services[idx].used) idx += 1;
    if (idx == max_services) {
        _ = usys.capDrop(cap);
        return null;
    }
    const sv = &services[idx];
    sv.* = .{ .used = true, .gen = sv.gen +% 1, .chan = cap };
    browse_conn = svcId(idx);
    browse_node = node;
    return sv;
}

/// `browse-rows NODE PATH` → the folder's rows from that node's browse
/// service, `{id, cells}` ready for the list widget (ok rows / err word).
fn browseRows(it: *mshl.Interp, node: u64, path: []const u8) mshl.Error!Value {
    const sv = browseServiceFor(node) orelse return try errResult(it, "unreachable");
    const Req = struct { path: []const u8 };
    const req = try mshl.toValue(it.arena, Req{ .path = path });
    // The browse handler returns its fs-rows list directly, so callService
    // wraps it as `ok <rows>` — exactly the shape the view matches on.
    const r = try callService(it, sv, req);
    // A dropped session drops the cache, so the next render re-dials.
    if (r == .result and !r.result.ok) {
        closeService(browse_conn);
        browse_conn = 0;
        browse_node = 0;
    }
    return r;
}

// The members-listing buffer, attached to fabsvc once and reused: the
// explorer's view calls net-rows every render, and fabsvc does not unmap a
// previous attach_buf, so re-attaching each render would leak a mapping
// there. One buffer, attached lazily, held for the program's life (this is
// the sole members client — dnsd uses the race-free member_state query).
var members_shm: u64 = 0; // held (never dropped) to keep the buffer's cap alive for the program's life
var members_va: usize = 0;

fn membersBuf() ?[*]u8 {
    if (members_va != 0) return @ptrFromInt(members_va);
    const sh = usys.shmCreate(1);
    if (sh.err != .ok) return null;
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) {
        _ = usys.capDrop(sh.data[0]);
        return null;
    }
    switch (usys.callTyped(shared.FabReq, shared.FabResp, fab_chan, .attach_buf, sh.data[0])) {
        .ok => {},
        .err => {
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.capDrop(sh.data[0]);
            return null;
        },
    }
    members_shm = sh.data[0];
    members_va = m.data[0];
    return @ptrFromInt(members_va);
}

/// `net-rows` → one `{id, cells}` row per live fabric member other than
/// this node (id = the node number, cells = ["Node N", "F MB"]), built in
/// the arena for the Network sidebar. An empty list when there is no
/// fabric or the query fails — the sidebar simply shows no peers.
/// `node-rows SELECTED`: every member of the fabric this node can see —
/// itself included, and peers that have gone away — as list rows
/// { id, cells: [name, role, state, free memory] }, plus what the
/// selection is: `have`, `node`, `self`, `up`, `free_mb`, and a summary.
/// `available` is false without a fabric cap (a machine on its own).
fn nodeRows(it: *mshl.Interp, selected: []const u8) mshl.Error!Value {
    const a = it.arena;
    const none = .{
        .rows = Value{ .list = &.{} },
        .available = false,
        .have = false,
        .node = @as(i64, 0),
        .self = false,
        .up = false,
        .free_mb = @as(i64, 0),
        .summary = "This machine is not part of a fabric.",
    };
    if (fab_chan == 0) return try mshl.toValue(a, none);
    const buf = membersBuf() orelse return try mshl.toValue(a, none);
    const n = switch (usys.callTyped(shared.FabReq, shared.FabResp, fab_chan, .members, 0)) {
        .ok => |rep| switch (rep) {
            .num => |q| q.n,
            else => return try mshl.toValue(a, none),
        },
        .err => return try mshl.toValue(a, none),
    };
    var rows: std.ArrayList(Value) = .empty;
    var nup: u64 = 0;
    var have = false;
    var sel_node: u64 = 0;
    var sel_self = false;
    var sel_up = false;
    var sel_free: u64 = 0;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        const rec = buf[i * shared.fab_member_size ..];
        const node: u64 = @as(u64, rec[0]) | (@as(u64, rec[1]) << 8);
        const up = rec[2] != 0;
        const self = rec[3] != 0;
        const free_mb: u64 = @as(u64, rec[4]) | (@as(u64, rec[5]) << 8);
        if (up) nup += 1;
        const id = try std.fmt.allocPrint(a, "{d}", .{node});
        const cells = try a.alloc(Value, 4);
        cells[0] = .{ .str = try std.fmt.allocPrint(a, "Node {d}", .{node}) };
        cells[1] = .{ .str = if (self) "This machine" else "Peer" };
        cells[2] = .{ .str = if (up) "Up" else "Unreachable" };
        cells[3] = .{ .str = if (up) try std.fmt.allocPrint(a, "{f} free", .{shared.sizes.fmt(free_mb << 20)}) else "" };
        try rows.append(a, try mshl.toValue(a, .{ .id = id, .cells = Value{ .list = cells } }));
        if (std.mem.eql(u8, selected, id)) {
            have = true;
            sel_node = node;
            sel_self = self;
            sel_up = up;
            sel_free = free_mb;
        }
    }
    var sb: [160]u8 = undefined;
    const summary = try a.dupe(u8, std.fmt.bufPrint(&sb, "{d} node{s} in the fabric, {d} reachable.", .{ rows.items.len, if (rows.items.len == 1) "" else "s", nup }) catch "");
    // One line when the membership changes, not per tick: a node joining
    // or leaving is news, a node still being there is not.
    if (log_h != 0 and (rows.items.len != nodes_seen or nup != nodes_up_seen)) {
        nodes_seen = rows.items.len;
        nodes_up_seen = nup;
        var lb: [96]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&lb, "nodes: members={d} up={d}", .{ rows.items.len, nup }) catch "nodes: members");
        // And which row is which node, so a host driving the pointer can
        // click a particular one (the order is the fabric's, not ours).
        for (rows.items, 0..) |r, ri| {
            const idv = if (r == .record) r.record.get("id") orelse Value.nothing else Value.nothing;
            if (idv != .str) continue;
            _ = usys.log(log_h, std.fmt.bufPrint(&lb, "nodes: row {d} node={s}", .{ ri, idv.str }) catch "nodes: row");
        }
    }
    return try mshl.toValue(a, .{
        .rows = Value{ .list = rows.items },
        .available = true,
        .have = have,
        .node = @as(i64, @intCast(sel_node)),
        .self = sel_self,
        .up = sel_up,
        .free_mb = @as(i64, @intCast(sel_free)),
        .summary = summary,
    });
}
var nodes_seen: usize = 0;
var nodes_up_seen: u64 = 0;

fn netRows(it: *mshl.Interp) mshl.Error!Value {
    const a = it.arena;
    if (fab_chan == 0) return .{ .list = &.{} };
    const buf = membersBuf() orelse return .{ .list = &.{} };
    const n = switch (usys.callTyped(shared.FabReq, shared.FabResp, fab_chan, .members, 0)) {
        .ok => |rep| switch (rep) {
            .num => |q| q.n,
            else => return .{ .list = &.{} },
        },
        .err => return .{ .list = &.{} },
    };
    var rows: std.ArrayList(Value) = .empty;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        const rec = buf[i * shared.fab_member_size ..];
        const node: u64 = @as(u64, rec[0]) | (@as(u64, rec[1]) << 8);
        const up = rec[2] != 0;
        const self = rec[3] != 0;
        const free_mb: u64 = @as(u64, rec[4]) | (@as(u64, rec[5]) << 8);
        if (self or !up) continue; // only reachable peers a user can browse
        const cells = try a.alloc(Value, 2);
        cells[0] = .{ .str = try std.fmt.allocPrint(a, "Node {d}", .{node}) };
        cells[1] = .{ .str = try std.fmt.allocPrint(a, "{f}", .{shared.sizes.fmt(free_mb << 20)}) };
        const keys = try a.alloc([]const u8, 2);
        keys[0] = "id";
        keys[1] = "cells";
        const vals = try a.alloc(Value, 2);
        vals[0] = .{ .str = try std.fmt.allocPrint(a, "{d}", .{node}) };
        vals[1] = .{ .list = cells };
        try rows.append(a, .{ .record = .{ .keys = keys, .vals = vals } });
    }
    return .{ .list = rows.items }; // arena-backed, so the slice outlives this call
}

pub fn signature(name: []const u8) ?mshl.Signature {
    if (std.mem.eql(u8, name, "net-rows")) return .{ .ret = .list };
    if (std.mem.eql(u8, name, "browse-rows")) return .{ .params = &.{ .{ .name = "node", .shape = .int }, .{ .name = "path", .shape = .string } }, .ret = rows_result };
    if (std.mem.eql(u8, name, "signal")) return .{ .ret = signal_result };
    if (std.mem.eql(u8, name, "wait")) return .{ .params = &.{.{ .name = "signal", .shape = signal_kind, .optional = true }}, .input = .{ .optional = signal_kind }, .ret = .int };
    if (std.mem.eql(u8, name, "notify")) return .{ .params = &.{ .{ .name = "node", .shape = .int }, .{ .name = "name", .shape = .string }, .{ .name = "bits", .shape = .int, .optional = true } }, .ret = call_result };
    if (std.mem.eql(u8, name, "spawn")) return .{ .params = &.{.{ .name = "handler", .shape = .function }}, .ret = worker_result };
    if (std.mem.eql(u8, name, "serve")) return .{ .params = &.{ .{ .name = "listener", .shape = listener_kind }, .{ .name = "handler", .shape = .function }, .{ .name = "count", .shape = .int, .optional = true } }, .ret = serve_result };
    if (std.mem.eql(u8, name, "call")) return .{ .params = &.{ .{ .name = "worker", .shape = callable_kind }, .{ .name = "input", .optional = true } }, .input = .{ .optional = .any }, .ret = call_result };
    if (std.mem.eql(u8, name, "dispatch")) return .{ .params = &.{ .{ .name = "worker", .shape = worker_kind }, .{ .name = "input", .optional = true } }, .input = .{ .optional = .any }, .ret = call_result };
    if (std.mem.eql(u8, name, "await")) return .{ .params = &.{.{ .name = "worker", .shape = worker_kind }}, .input = .{ .optional = worker_kind }, .ret = call_result };
    if (std.mem.eql(u8, name, "race")) return .{ .params = &.{.{ .name = "workers", .shape = .list }}, .input = .{ .optional = .list }, .ret = worker_result };
    if (std.mem.eql(u8, name, "publish")) return .{ .params = &.{ .{ .name = "name", .shape = .string }, .{ .name = "target", .shape = publishable_kind } }, .ret = call_result };
    if (std.mem.eql(u8, name, "lookup")) return .{ .params = &.{ .{ .name = "node", .shape = .int }, .{ .name = "name", .shape = .string } }, .ret = service_result };
    if (std.mem.eql(u8, name, "dial")) return .{ .params = &.{ .{ .name = "node_or_name", .shape = .{ .one_of = &.{ .string, .int } } }, .{ .name = "name", .shape = .string, .optional = true } }, .ret = service_result };
    if (std.mem.eql(u8, name, "launch")) return .{ .params = &.{.{ .name = "unit", .shape = .string }}, .ret = call_result };
    // `unit-up NAME` reports whether init has that unit up right now (its
    // domain alive) — the desktop dock polls it to clear a pill's *running*
    // mark when the app it launched exits. Reachable only from a program
    // that holds init's front channel.
    if (std.mem.eql(u8, name, "confirm")) return .{ .params = &.{.{ .name = "question", .shape = .string }}, .ret = .bool };
    if (std.mem.eql(u8, name, "build-info")) return .{ .ret = build_result };
    if (std.mem.eql(u8, name, "disks")) return .{ .ret = disks_result };
    if (std.mem.eql(u8, name, "unit-grants")) return .{ .ret = .list };
    if (std.mem.eql(u8, name, "note")) return .{ .params = &.{.{ .name = "line", .shape = .string }}, .ret = .bool };
    if (std.mem.eql(u8, name, "update-digest")) return .{ .params = &.{ .{ .name = "dir", .shape = .string }, .{ .name = "file", .shape = .string } }, .ret = install_result };
    if (std.mem.eql(u8, name, "update-apply")) return .{ .params = &.{.{ .name = "dir", .shape = .string }}, .ret = install_result };
    if (std.mem.eql(u8, name, "update-verify")) return .{ .params = &.{.{ .name = "dir", .shape = .string }}, .ret = install_result };
    if (std.mem.eql(u8, name, "boot-flags")) return .{ .ret = install_result };
    if (std.mem.eql(u8, name, "boot-flags-set") or std.mem.eql(u8, name, "boot-flags-next")) return .{ .params = &.{.{ .name = "flags", .shape = .string }}, .ret = install_result };
    if (std.mem.eql(u8, name, "sysinstall")) return .{ .params = &.{.{ .name = "confirm", .shape = .int, .optional = true }}, .ret = install_result };
    if (std.mem.eql(u8, name, "unit-up")) return .{ .params = &.{.{ .name = "unit", .shape = .string }}, .ret = .bool };
    // The machine's units, through the machine's init (see machine_init):
    // start one, ask whether it is up, stop one.
    if (std.mem.eql(u8, name, "machine-launch")) return .{ .params = &.{.{ .name = "unit", .shape = .string }}, .ret = call_result };
    if (std.mem.eql(u8, name, "machine-unit-up")) return .{ .params = &.{.{ .name = "unit", .shape = .string }}, .ret = .bool };
    if (std.mem.eql(u8, name, "machine-unit-stop")) return .{ .params = &.{.{ .name = "unit", .shape = .string }}, .ret = .bool };
    // `unit-rows SORT` is the Activity app's table: every unit this
    // program's init supervises, with what each costs, as list-widget rows
    // ordered by SORT (name, state, cpu, mem, threads, restarts) plus the
    // totals; `unit-stop NAME` asks init to stop one (destroy + no
    // restart). Both reach only the caller's own init: a session app sees
    // and stops its session's apps, never another user's or the system's.
    if (std.mem.eql(u8, name, "unit-rows")) return .{ .params = &.{ .{ .name = "sort", .shape = .string }, .{ .name = "selected", .shape = .string } }, .ret = .record };
    if (std.mem.eql(u8, name, "unit-stop")) return .{ .params = &.{.{ .name = "unit", .shape = .string }}, .ret = .bool };
    // `sys-stats` is the machine itself: memory used of total, cores,
    // uptime, each core's load and the whole machine's over the interval
    // since the previous call, plus the last 60 samples of CPU and memory
    // (this program's own history, kept between calls) for a chart.
    if (std.mem.eql(u8, name, "sys-stats")) return .{ .ret = .record };
    // `domain-rows SORT` is the machine's ledger: every domain, as a tree
    // by name or flat by a cost, with its state, CPU over the interval,
    // memory and kernel-object use of budget, and threads. Needs the
    // introspect (or spawner) cap; without one, `available` is false.
    if (std.mem.eql(u8, name, "domain-rows")) return .{ .params = &.{.{ .name = "sort", .shape = .string }}, .ret = .record };
    // `log-rows FILTER PAUSED`: the machine log as rows { id, cells:
    // [time, source, message], text }, newest last, lines containing
    // FILTER; `available` false without the introspect grant. Paused, it
    // pulls nothing new. For the Console app.
    if (std.mem.eql(u8, name, "log-rows")) return .{ .params = &.{ .{ .name = "filter", .shape = .string }, .{ .name = "paused", .shape = .bool } }, .ret = .record };
    if (std.mem.eql(u8, name, "node-rows")) return .{ .params = &.{.{ .name = "selected", .shape = .string }}, .ret = .record };
    if (std.mem.eql(u8, name, "power")) return .{ .params = &.{.{ .name = "action", .shape = .string }}, .ret = .bool };
    return null;
}

/// null = not for us: `spawn`, `call`, and `close`/`status` on a worker
/// handle (other handles fall through to the socket/tls commands).
pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!?Value {
    const is = std.mem.eql;
    if (is(u8, name, "spawn")) {
        if (spawner == 0 or loadStage == null) return it.fail("spawn: this program cannot spawn (no spawner)", .{});
        const src = switch (args[0]) {
            .func => |cl| cl.src,
            else => return it.fail("spawn: a block or function expected, got a {s}", .{args[0].typeName()}),
        };
        const stage_handle = loadStage.?(it) orelse return try errResult(it, "unreadable");
        return switch (spawnWorker(stage_handle, src)) {
            .conn => |c| try okResult(it, try it.newHandle("worker", c, &workers, dropWorker)),
            .failed => |m| try errResult(it, m),
        };
    }
    if (is(u8, name, "serve")) {
        if (spawner == 0 or loadStage == null) return it.fail("serve: this program cannot spawn workers (no spawner)", .{});
        if (args.len < 2) return it.fail("serve: a listener and a handler expected", .{});
        if (args[0] != .handle or !is(u8, args[0].handle.kind, "listener")) return it.fail("serve: a listener expected, got a {s}", .{args[0].typeName()});
        if (args[0].handle.closed) return it.fail("serve: the listener is closed", .{});
        const src = switch (args[1]) {
            .func => |cl| cl.src,
            else => return it.fail("serve: a handler block expected, got a {s}", .{args[1].typeName()}),
        };
        var count: ?i64 = null;
        if (args.len > 2) {
            if (args[2] != .int or args[2].int < 1) return it.fail("serve: the count must be a positive int", .{});
            count = args[2].int;
        }
        const n: *netcmds.Net = @ptrCast(@alignCast(args[0].handle.ctx));
        return try poolServe(it, n, args[0].handle.id, src, count);
    }
    if (is(u8, name, "call")) {
        // The worker (or a looked-up service) is the first argument; the
        // request is the piped input (`x | call $w`) or the second arg.
        if (args.len < 1) return it.fail("call: a worker expected", .{});
        const in_val: Value = if (input) |v| v else if (args.len > 1) args[1] else .nothing;
        // A socket handed to a worker: it crosses (handed off), the rest
        // is the worker serving the connection.
        if (in_val == .handle and is(u8, in_val.handle.kind, "socket") and !in_val.handle.closed and args[0] == .handle and is(u8, args[0].handle.kind, "worker")) {
            const w = try workerArg(it, args[0]);
            return try callServeSocket(it, w, in_val);
        }
        if (!in_val.isData()) return it.fail("call: the input is a {s}, which cannot cross to a worker (only data can)", .{in_val.typeName()});
        if (args[0] == .handle and is(u8, args[0].handle.kind, "service")) {
            if (args[0].handle.closed) return it.fail("call: the service is closed", .{});
            const sv = svcSlot(args[0].handle.id) orelse return it.fail("call: the service is closed", .{});
            return try callService(it, sv, in_val);
        }
        const w = try workerArg(it, args[0]);
        return try callWorker(it, w, in_val);
    }
    if (is(u8, name, "dispatch")) {
        if (args.len < 1) return it.fail("dispatch: a worker expected", .{});
        const w = try workerArg(it, args[0]);
        const in_val: Value = if (input) |v| v else if (args.len > 1) args[1] else .nothing;
        // A socket dispatched to a worker: it serves the connection while
        // we go on (concurrent serve, reaped by await/race).
        if (in_val == .handle and is(u8, in_val.handle.kind, "socket") and !in_val.handle.closed) {
            return try dispatchServeSocket(it, w, in_val);
        }
        if (!in_val.isData()) return it.fail("dispatch: the input is a {s}, which cannot cross to a worker (only data can)", .{in_val.typeName()});
        return try dispatchWorker(it, w, in_val);
    }
    if (is(u8, name, "await")) {
        const wv = input orelse (if (args.len > 0) args[0] else return it.fail("await: a worker expected", .{}));
        const w = try workerArg(it, wv);
        return try awaitWorker(it, w);
    }
    if (is(u8, name, "race")) {
        const lv = input orelse (if (args.len > 0) args[0] else return it.fail("race: a list of workers expected", .{}));
        if (lv != .list) return it.fail("race: a list of workers expected, got a {s}", .{lv.typeName()});
        return try raceWorkers(it, lv.list);
    }
    if (is(u8, name, "signal")) {
        return try newSignalHandle(it);
    }
    if (is(u8, name, "wait")) {
        const hv = input orelse (if (args.len > 0) args[0] else return it.fail("wait: a signal expected", .{}));
        if (hv != .handle or !is(u8, hv.handle.kind, "signal")) return it.fail("wait: a signal expected, got a {s}", .{hv.typeName()});
        const s = sigSlot(hv.handle.id) orelse return it.fail("wait: this signal is closed", .{});
        const w = usys.notifyWait(s.notif);
        if (w.err != .ok) return it.fail("wait: the notification failed", .{});
        return .{ .int = @intCast(w.data[0]) };
    }
    if (is(u8, name, "notify")) {
        if (fab_chan == 0) return it.fail("notify: this program has no fabric", .{});
        if (args.len < 2 or args[0] != .int or args[1] != .str) return it.fail("notify: NODE NAME [BITS] expected", .{});
        if (args[1].str.len == 0 or args[1].str.len > 16) return it.fail("notify: a signal name is 1..16 bytes", .{});
        const node: u64 = @intCast(@max(args[0].int, 0));
        const bits: u64 = if (args.len >= 3 and args[2] == .int) @intCast(@max(args[2].int, 0)) else 1;
        return try signalRemote(it, node, args[1].str, bits);
    }
    if (is(u8, name, "publish")) {
        if (fab_chan == 0) return it.fail("publish: this program has no fabric", .{});
        if (args.len < 2 or args[0] != .str) return it.fail("publish: NAME WORKER|SIGNAL expected", .{});
        if (args[0].str.len == 0 or args[0].str.len > 16) return it.fail("publish: a service name is 1..16 bytes", .{});
        // A signal handle publishes as a signal export; a worker as a
        // callable service.
        if (args[1] == .handle and is(u8, args[1].handle.kind, "signal")) {
            const s = sigSlot(args[1].handle.id) orelse return it.fail("publish: this signal is closed", .{});
            return try publishSignal(it, args[0].str, s.notif);
        }
        const w = try workerArg(it, args[1]);
        return try publishWorker(it, args[0].str, w);
    }
    if (is(u8, name, "lookup")) {
        if (fab_chan == 0) return it.fail("lookup: this program has no fabric", .{});
        if (args.len < 2 or args[0] != .int or args[1] != .str) return it.fail("lookup: NODE NAME expected", .{});
        const node: u64 = @intCast(@max(args[0].int, 0));
        if (args[1].str.len == 0 or args[1].str.len > 16) return it.fail("lookup: a service name is 1..16 bytes", .{});
        return try lookupService(it, node, args[1].str);
    }
    if (is(u8, name, "dial")) {
        if (args.len == 0) return it.fail("dial: a service name (or NODE NAME) expected", .{});
        if (args.len >= 2) {
            // dial NODE NAME: reach a durable service unit on another node
            // through the fabric — its init starts and supervises it.
            if (fab_chan == 0) return it.fail("dial: this program has no fabric", .{});
            if (args[0] != .int or args[1] != .str) return it.fail("dial: NODE NAME expected", .{});
            const node: u64 = @intCast(@max(args[0].int, 0));
            if (args[1].str.len > 16) return it.fail("dial: a service name is at most 16 bytes", .{});
            return try remoteConnect(it, node, args[1].str);
        }
        if (init_chan == 0) return it.fail("dial: this program cannot reach init", .{});
        if (args[0] != .str) return it.fail("dial: a service name expected, got a {s}", .{args[0].typeName()});
        if (args[0].str.len > 16) return it.fail("dial: a service name is at most 16 bytes", .{});
        return try dialService(it, args[0].str);
    }
    if (is(u8, name, "net-rows")) {
        return try netRows(it);
    }
    if (is(u8, name, "browse-rows")) {
        if (fab_chan == 0) return it.fail("browse-rows: this program has no fabric", .{});
        if (args.len < 2 or args[0] != .int or args[1] != .str) return it.fail("browse-rows: NODE PATH expected", .{});
        return try browseRows(it, @intCast(@max(args[0].int, 0)), args[1].str);
    }
    if (is(u8, name, "launch")) {
        if (init_chan == 0) return it.fail("launch: this program cannot reach init", .{});
        if (args.len == 0 or args[0] != .str) return it.fail("launch: a unit name expected", .{});
        if (args[0].str.len == 0 or args[0].str.len > 16) return it.fail("launch: a unit name is 1..16 bytes", .{});
        return try launchUnit(it, args[0].str);
    }
    if (is(u8, name, "power")) {
        // "shutdown" or "restart": ask our init to end — the session's
        // init hands it up to the system's, whose exit the kernel answers.
        if (init_chan == 0) return it.fail("power: this program cannot reach init", .{});
        if (args.len == 0 or args[0] != .str) return it.fail("power: shutdown or restart expected", .{});
        const action: shared.PowerAction = if (is(u8, args[0].str, "restart")) .restart else if (is(u8, args[0].str, "shutdown")) .off else return it.fail("power: shutdown or restart expected", .{});
        const ok = switch (usys.callTyped(shared.InitRequest, shared.InitReply, init_chan, .{ .power = .{ .action = @intFromEnum(action) } }, 0)) {
            .ok => |r| r == .powering,
            .err => |e| e == .peer_dead, // init went down with the request
        };
        return .{ .bool = ok };
    }
    if (is(u8, name, "disks")) return try disks(it);
    if (is(u8, name, "unit-grants")) return try unitGrants(it);
    if (is(u8, name, "build-info")) {
        const f = build_text orelse return try errResult(it, "this program was not given the system's build record");
        const text = f() orelse return try errResult(it, "the system's build record is not in the boot archive");
        return try it.mkResult(true, .{ .str = try it.arena.dupe(u8, text) });
    }
    if (is(u8, name, "confirm")) return .{ .bool = if (ask) |f| f(args[0].str) else false };
    if (is(u8, name, "note")) {
        if (tell) |f| f(args[0].str) else if (log_h != 0) _ = usys.log(log_h, args[0].str);
        return .{ .bool = true };
    }
    if (is(u8, name, "update-digest")) return try sysUpdate(it, args[0].str, .{ .digest = args[1].str });
    if (is(u8, name, "update-apply")) return try sysUpdate(it, args[0].str, .apply);
    if (is(u8, name, "update-verify")) return try sysUpdate(it, args[0].str, .check);
    if (is(u8, name, "boot-flags")) return try bootFlags(it, "flags", "");
    if (is(u8, name, "boot-flags-set")) return try bootFlags(it, "flags-set", args[0].str);
    if (is(u8, name, "boot-flags-next")) return try bootFlags(it, "flags-next", args[0].str);
    if (is(u8, name, "sysinstall")) return try sysInstall(it, if (args.len > 0 and args[0] == .int) args[0].int else null);
    if (is(u8, name, "unit-up")) {
        if (init_chan == 0) return it.fail("unit-up: this program cannot reach init", .{});
        if (args.len == 0 or args[0] != .str) return it.fail("unit-up: a unit name expected", .{});
        if (args[0].str.len == 0 or args[0].str.len > 16) return it.fail("unit-up: a unit name is 1..16 bytes", .{});
        return .{ .bool = unitUp(args[0].str) };
    }
    if (is(u8, name, "unit-rows")) {
        if (init_chan == 0) return it.fail("unit-rows: this program cannot reach init", .{});
        if (args.len < 2 or args[0] != .str or args[1] != .str) return it.fail("unit-rows: SORT SELECTED expected", .{});
        return try unitRows(it, args[0].str, args[1].str);
    }
    if (is(u8, name, "domain-rows")) {
        if (args.len == 0 or args[0] != .str) return it.fail("domain-rows: a sort column expected", .{});
        return try domainRows(it, args[0].str);
    }
    if (is(u8, name, "node-rows")) {
        if (args.len == 0 or args[0] != .str) return it.fail("node-rows: the selected node's id expected", .{});
        return try nodeRows(it, args[0].str);
    }
    if (is(u8, name, "log-rows")) {
        if (args.len < 2 or args[0] != .str or args[1] != .bool) return it.fail("log-rows: a filter and a paused flag expected", .{});
        return try logRows(it, args[0].str, args[1].bool);
    }
    if (is(u8, name, "sys-stats")) {
        if (init_chan == 0) return it.fail("sys-stats: this program cannot reach init", .{});
        return try sysStats(it);
    }
    if (is(u8, name, "machine-launch") or is(u8, name, "machine-unit-up") or is(u8, name, "machine-unit-stop")) {
        if (args.len == 0 or args[0] != .str) return it.fail("{s}: a unit name expected", .{name});
        if (args[0].str.len == 0 or args[0].str.len > 16) return it.fail("{s}: a unit name is 1..16 bytes", .{name});
        if (is(u8, name, "machine-launch")) return try machineLaunch(it, args[0].str);
        if (is(u8, name, "machine-unit-up")) return .{ .bool = unitUpOn(machine_init, args[0].str) };
        return .{ .bool = machineStop(args[0].str) };
    }
    if (is(u8, name, "unit-stop")) {
        if (init_chan == 0) return it.fail("unit-stop: this program cannot reach init", .{});
        if (args.len == 0 or args[0] != .str) return it.fail("unit-stop: a unit name expected", .{});
        if (args[0].str.len == 0 or args[0].str.len > 16) return it.fail("unit-stop: a unit name is 1..16 bytes", .{});
        const w = shared.strToWords(args[0].str);
        const ok = switch (usys.callTyped(shared.InitRequest, shared.InitReply, init_chan, .{ .stop_named = .{ .a = w[0], .b = w[1] } }, 0)) {
            .ok => |r| r == .stopped,
            .err => false,
        };
        var l: [64]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&l, "activity: stop {s} ok={}", .{ args[0].str, ok }) catch "activity: stop");
        return .{ .bool = ok };
    }
    // close / status on a service handle.
    const hv = input orelse (if (args.len > 0) args[0] else return null);
    if (hv == .handle and is(u8, hv.handle.kind, "service")) {
        if (is(u8, name, "close")) {
            if (!hv.handle.closed) {
                closeService(hv.handle.id);
                it.closeHandle(hv);
            }
            return .nothing;
        }
        if (is(u8, name, "status")) {
            return .{ .str = if (hv.handle.closed or svcSlot(hv.handle.id) == null) "closed" else "alive" };
        }
        return null;
    }
    // close / status on a worker handle only.
    if (hv != .handle or !is(u8, hv.handle.kind, "worker")) return null;
    if (is(u8, name, "close")) {
        if (!hv.handle.closed) {
            close(hv.handle.id);
            it.closeHandle(hv);
        }
        return .nothing;
    }
    if (is(u8, name, "status")) {
        return .{ .str = if (hv.handle.closed or slotOf(hv.handle.id) == null) "closed" else "alive" };
    }
    return null;
}

fn workerArg(it: *mshl.Interp, v: Value) mshl.Error!*Worker {
    if (v != .handle or !std.mem.eql(u8, v.handle.kind, "worker")) return it.fail("call: a worker expected, got a {s}", .{v.typeName()});
    if (v.handle.closed) return it.fail("call: the worker is closed", .{});
    return slotOf(v.handle.id) orelse return it.fail("call: the worker is closed", .{});
}

/// Turn a worker's reply (its value/error in `buf`) into a result.
fn replyToValue(it: *mshl.Interp, buf: [*]u8, buf_len: usize, rep: shared.WorkResp) mshl.Error!Value {
    return switch (rep) {
        .value => |v| blk: {
            if (v.len == 0) break :blk try okResult(it, .nothing);
            if (v.len > buf_len) break :blk try errResult(it, "the worker's value overran the buffer");
            const text = try it.arena.dupe(u8, buf[0..v.len]);
            break :blk try okResult(it, try mshl.tableize(it.arena, try it.parseData(text)));
        },
        .failed => |e| try errResult(it, try it.arena.dupe(u8, buf[0..@min(e.len, buf_len)])),
        .refused => try errResult(it, "the worker refused"),
        .ok => try okResult(it, .nothing),
    };
}

/// Write the request into the worker's buffer; returns its length or an
/// error result if it does not fit.
fn loadRequest(it: *mshl.Interp, w: *Worker, in_val: Value) mshl.Error!union(enum) { len: usize, err: Value } {
    var in_text: std.ArrayList(u8) = .empty;
    if (in_val != .nothing) try mshl.writeData(in_val, it.arena, &in_text);
    if (in_text.items.len > w.buf_len) return .{ .err = try errResult(it, "the request is larger than the buffer") };
    @memcpy(w.buf[0..in_text.items.len], in_text.items);
    return .{ .len = in_text.items.len };
}

/// Hand a connected socket to a worker and run its handler with `$in`
/// the socket. netsvc moves the socket to a fresh net view; that view's
/// cap goes to the worker (attach_net), and the worker serves the socket
/// by its number. The socket is consumed here — the caller's handle no
/// longer owns it.
/// Hand a socket to a worker and set it serving (async): hand off the
/// socket, give the worker the resulting net view, and send `serve` —
/// the worker acks, runs its handler on the socket, and rings the
/// doorbell when done, so many connections serve at once. Returns an
/// error result on failure, or null on success (the worker is pending).
fn startServe(it: *mshl.Interp, w: *Worker, sv: Value) mshl.Error!?Value {
    const n: *netcmds.Net = @ptrCast(@alignCast(sv.handle.ctx));
    if (startServeRaw(w, n, sv.handle.id)) |m| return try errResult(it, m);
    it.closeHandle(sv); // the socket moved; our handle no longer owns it
    return null;
}

/// The core of `startServe`, working on a raw socket number on view `n`
/// rather than a socket Value — the built-in `serve` uses it directly so
/// its accept loop makes no per-connection interpreter handle. Returns an
/// error message on failure, or null on success (the worker is pending).
fn startServeRaw(w: *Worker, n: *netcmds.Net, id: u64) ?[]const u8 {
    if (w.published) return "the worker is published; reach it through lookup";
    if (w.pending) return "the worker is already running";
    const cap = netcmds.handoff(n, id) orelse return "the socket could not be handed off";
    switch (usys.callTyped(shared.WorkReq, shared.WorkResp, w.chan, .attach_net, cap)) {
        .ok => |rep| if (rep != .ok) {
            _ = usys.capDrop(cap);
            return "the worker refused the net view";
        },
        .err => {
            _ = usys.capDrop(cap);
            return "the worker vanished";
        },
    }
    _ = usys.capDrop(cap); // the worker holds its own ref now
    ready_mask &= ~(@as(u64, 1) << w.bit); // a fresh run
    switch (usys.callTyped(shared.WorkReq, shared.WorkResp, w.chan, .{ .serve = .{ .idx = id } }, 0)) {
        .ok => |rep| if (rep != .ok) return "the worker refused to serve",
        .err => return "the worker vanished",
    }
    w.pending = true;
    return null;
}

/// `socket | call $w`: serve the connection and wait for the handler's
/// value (synchronous).
fn callServeSocket(it: *mshl.Interp, w: *Worker, sv: Value) mshl.Error!Value {
    if (try startServe(it, w, sv)) |e| return e;
    return try awaitWorker(it, w);
}

/// `socket | dispatch $w`: serve the connection and go on — `await`/
/// `race` reaps the worker when it finishes (concurrent serve).
fn dispatchServeSocket(it: *mshl.Interp, w: *Worker, sv: Value) mshl.Error!Value {
    if (try startServe(it, w, sv)) |e| return e;
    return try okResult(it, .nothing);
}

// -------------------------------------------------- built-in serve pool
//
// `serve $listener { handler } [count]` is the concurrent-serve script
// pattern made a command: accept connections and hand each to a fresh
// worker running the handler block (with `$in` the socket), up to
// `max_workers` serving at once. When the pool is full the accept loop
// waits on the doorbell for one worker to finish and reaps it (its
// domain torn down, its value discarded) before taking the next; at the
// end every worker still serving is drained. A worker attaches exactly
// one net view — the handed-off socket's, torn down with its domain — so
// there is no per-connection view leak; the pool bounds concurrency.

fn removeInflight(inflight: []Conn, n_inflight: *usize, i: usize) void {
    n_inflight.* -= 1;
    inflight[i] = inflight[n_inflight.*]; // swap-remove; order does not matter
}

/// Wait on the doorbell until one in-flight worker has finished serving
/// (its handler returned, so its response is already sent), then tear it
/// down and drop it from the list. Requires `n_inflight.* > 0`.
fn reapOneServe(inflight: []Conn, n_inflight: *usize) void {
    var wanted: u64 = 0;
    for (inflight[0..n_inflight.*]) |c| {
        if (slotOf(c)) |w| if (w.pending) {
            wanted |= @as(u64, 1) << w.bit;
        };
    }
    if (wanted != 0 and doorbell != 0) {
        while (ready_mask & wanted == 0) {
            const r = usys.notifyWait(doorbell);
            if (r.err != .ok) break;
            ready_mask |= r.data[0];
        }
    }
    // Reap the first ready worker (with no doorbell, or a failed wait,
    // the first worker — it is done or gone either way).
    var i: usize = 0;
    while (i < n_inflight.*) : (i += 1) {
        const w = slotOf(inflight[i]) orelse {
            removeInflight(inflight, n_inflight, i);
            return;
        };
        if (doorbell == 0 or (ready_mask & (@as(u64, 1) << w.bit)) != 0) {
            ready_mask &= ~(@as(u64, 1) << w.bit);
            close(inflight[i]);
            removeInflight(inflight, n_inflight, i);
            return;
        }
    }
    // A successful wait always flags one of the wanted bits, so this is a
    // safety net: reap the first to avoid stalling.
    close(inflight[0]);
    removeInflight(inflight, n_inflight, 0);
}

fn drainServe(inflight: []Conn, n_inflight: *usize) void {
    while (n_inflight.* > 0) reapOneServe(inflight, n_inflight);
}

/// The built-in `serve`: accept on listener `l` (view `n`) and hand each
/// connection to a worker running `src`, up to `max_workers` at once.
/// Returns the number of connections served (an int result), or an error
/// result if accept fails or no worker can be had for the first one.
fn poolServe(it: *mshl.Interp, n: *netcmds.Net, l: u64, src: []const u8, count: ?i64) mshl.Error!Value {
    const stage = loadStage.?(it) orelse return try errResult(it, "unreadable");
    var inflight: [max_workers]Conn = undefined;
    var n_inflight: usize = 0;
    var served: i64 = 0;
    while (count == null or served < count.?) {
        const id = switch (n.acceptRaw(l)) {
            .sock => |s| s,
            .failed => |m| {
                drainServe(&inflight, &n_inflight);
                return try errResult(it, m);
            },
        };
        // A worker for this connection: a fresh spawn, reaping one of ours
        // if every worker slot is taken (the pool is full).
        var out = spawnWorker(stage, src);
        if (out == .failed and std.mem.eql(u8, out.failed, "too_many")) {
            if (n_inflight == 0) {
                n.closeRaw(id); // no worker to serve it, and none to reap
                return try errResult(it, "serve: no worker slots are free");
            }
            reapOneServe(&inflight, &n_inflight);
            out = spawnWorker(stage, src);
        }
        const conn = switch (out) {
            .conn => |c| c,
            .failed => |m| {
                n.closeRaw(id);
                drainServe(&inflight, &n_inflight);
                return try errResult(it, m);
            },
        };
        const w = slotOf(conn).?;
        if (startServeRaw(w, n, id)) |_| {
            // This one connection could not be handed off; drop it and its
            // worker and keep serving — one client's failure is not the
            // server's. (If the socket moved, closeRaw here is a no-op.)
            close(conn);
            n.closeRaw(id);
            continue;
        }
        inflight[n_inflight] = conn;
        n_inflight += 1;
        served += 1;
    }
    drainServe(&inflight, &n_inflight);
    return try okResult(it, .{ .int = served });
}

fn callWorker(it: *mshl.Interp, w: *Worker, in_val: Value) mshl.Error!Value {
    if (w.published) return try errResult(it, "the worker is published; reach it through lookup");
    if (w.pending) return try errResult(it, "the worker is running; await it first");
    const len = switch (try loadRequest(it, w, in_val)) {
        .len => |n| n,
        .err => |e| return e,
    };
    return switch (usys.callTyped(shared.WorkReq, shared.WorkResp, w.chan, .{ .call = .{ .len = len } }, 0)) {
        .ok => |rep| try replyToValue(it, w.buf, w.buf_len, rep),
        .err => try errResult(it, "the worker vanished"),
    };
}

/// Async dispatch: hand the worker its input and let it compute while we
/// go on. The worker acks at once; its result waits for `await`.
fn dispatchWorker(it: *mshl.Interp, w: *Worker, in_val: Value) mshl.Error!Value {
    if (w.published) return try errResult(it, "the worker is published; reach it through lookup");
    if (w.pending) return try errResult(it, "the worker is already running");
    ready_mask &= ~(@as(u64, 1) << w.bit); // a fresh run: forget any old bell
    const len = switch (try loadRequest(it, w, in_val)) {
        .len => |n| n,
        .err => |e| return e,
    };
    return switch (usys.callTyped(shared.WorkReq, shared.WorkResp, w.chan, .{ .dispatch = .{ .len = len } }, 0)) {
        .ok => |rep| switch (rep) {
            .ok => blk: {
                w.pending = true;
                break :blk try okResult(it, .nothing);
            },
            else => try errResult(it, "the worker refused the start"),
        },
        .err => try errResult(it, "the worker vanished"),
    };
}

/// Join a started worker for its result (blocks until it is done).
fn awaitWorker(it: *mshl.Interp, w: *Worker) mshl.Error!Value {
    if (!w.pending) return try errResult(it, "nothing to await: the worker was not started");
    // Consume this worker's doorbell bit before collecting — so `await`
    // and `select` both drain the bell, and a ring from this run can
    // never linger to make a later `race` on a reused slot fire early.
    // With no doorbell, `collect` itself blocks until the worker is done.
    if (doorbell != 0) {
        const wanted = @as(u64, 1) << w.bit;
        while (ready_mask & wanted == 0) {
            const r = usys.notifyWait(doorbell);
            if (r.err != .ok) break;
            ready_mask |= r.data[0];
        }
        ready_mask &= ~wanted;
    }
    w.pending = false;
    return switch (usys.callTyped(shared.WorkReq, shared.WorkResp, w.chan, .collect, 0)) {
        .ok => |rep| try replyToValue(it, w.buf, w.buf_len, rep),
        .err => try errResult(it, "the worker vanished"),
    };
}

/// Wait until the first of `items` (dispatched workers) finishes, and
/// return that worker handle — the caller `await`s it for the result.
/// Blocks on the shared doorbell; a worker not dispatched is skipped.
fn raceWorkers(it: *mshl.Interp, items: []const Value) mshl.Error!Value {
    // The bits we are waiting for: the dispatched workers among `items`.
    var wanted: u64 = 0;
    for (items) |v| {
        if (v != .handle or !std.mem.eql(u8, v.handle.kind, "worker") or v.handle.closed) continue;
        const w = slotOf(v.handle.id) orelse continue;
        if (w.pending) wanted |= @as(u64, 1) << w.bit;
    }
    if (wanted == 0) return try errResult(it, "race: none of these workers is running");
    if (doorbell == 0) return try errResult(it, "race: no doorbell");
    // Wait until at least one wanted worker has rung.
    while (ready_mask & wanted == 0) {
        const r = usys.notifyWait(doorbell);
        if (r.err != .ok) return try errResult(it, "race: the wait failed");
        ready_mask |= r.data[0];
    }
    // Return the first ready worker in the list's order.
    for (items) |v| {
        if (v != .handle or !std.mem.eql(u8, v.handle.kind, "worker") or v.handle.closed) continue;
        const w = slotOf(v.handle.id) orelse continue;
        if (w.pending and (ready_mask & (@as(u64, 1) << w.bit)) != 0) return try okResult(it, v);
    }
    return try errResult(it, "race: no worker became ready");
}

pub const command_names = [_][]const u8{ "unit-grants", "disks", "build-info", "spawn", "serve", "call", "dispatch", "await", "race", "publish", "lookup", "dial", "launch", "signal", "wait", "notify", "unit-up", "unit-rows", "unit-stop", "sys-stats", "domain-rows", "log-rows", "node-rows", "net-rows", "browse-rows", "machine-launch", "machine-unit-up", "machine-unit-stop", "sysinstall", "update-digest", "update-apply", "update-verify", "boot-flags", "boot-flags-set", "boot-flags-next", "confirm", "note" };
