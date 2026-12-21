//! sitecheck — the machine's lists of known-bad sites. One domain owns
//! them: it fetches each enabled list from its source on a schedule,
//! compiles it (lib/sitelist.zig: entries to sorted 64-bit hashes),
//! keeps the compiled file in its own state folder, and answers one
//! question over its channel — is this host, or this URL, on a list,
//! and which (`SiteReq`). A browser asks before it goes to a site; it
//! holds an end that can ask and read status and nothing else.
//!
//! What it holds, and why each:
//!   net        a view of the network service: the lists' sources, by
//!              https only. In a drill a view filtered to the one
//!              fixture server; on the desktop an unrestricted view,
//!              since the sources are named hosts behind CDNs whose
//!              addresses change and netsvc's filtered view allows one
//!              address (ROADMAP: a host-allowlist view is owed).
//!   view       its state folder (`state/sitecheck`), read-write: the
//!              compiled lists and the administrator's choices.
//!   assets     the assets tier, read-only: the trust roots.
//!   conf       its table of sources (`boot/conf/sitecheck/`), read-only.
//! Its control end (badge 1, handed to init at `ready`) enables and
//! disables lists, adds an administrator's own, and asks for an update;
//! the users service hands it to an administrator's session alone.
//!
//! Two threads. The serving thread answers questions from memory under
//! a lock that the worker takes only to swap a list in or out; the
//! worker fetches, compiles, writes and loads, and is the only one that
//! touches the filesystem or the network. A fetch never holds the lock,
//! so a question is never waiting on the network or a compile. Every
//! loaded list sits in one region of hashes (`region`), packed from its
//! start; a list being compiled is built past the end of the packed ones
//! and moved down when it is installed, after the generation it replaces
//! is taken out. That move, under the lock, is the only time a question
//! waits (measured in the log line of each install).

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const fsc = @import("fsclient.zig");
const netcmds = @import("netcmds.zig");
const tlscmds = @import("tlscmds.zig");
const mosslib = @import("mosslib");
const sl = mosslib.sitelist;
const http = mosslib.http;
const mshl = mosslib.mshl;

comptime {
    asm (usys.imageHeader("sitecheck"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    var buf: [200]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&buf, "sitecheck: panic: {s} (at 0x{x})", .{ msg, ret_addr orelse 0 }) catch "sitecheck: panic");
    var fp: usize = @frameAddress();
    var depth: usize = 0;
    while (fp != 0 and depth < 10) : (depth += 1) {
        const frame: *const [2]usize = @ptrFromInt(fp);
        _ = usys.warn(glog, std.fmt.bufPrint(&buf, "sitecheck:   frame {d}: 0x{x}", .{ depth, frame[1] }) catch "?");
        if (frame[0] <= fp) break;
        fp = frame[0];
    }
    usys.exit(255);
}

var glog: u64 = 0;

fn logf(comptime fmt: []const u8, args: anytype) void {
    var b: [256]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&b, fmt, args) catch "sitecheck: (line too long)");
}

fn warnf(comptime fmt: []const u8, args: anytype) void {
    var b: [256]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&b, fmt, args) catch "sitecheck: (line too long)");
}

// ------------------------------------------------------------- sizes

/// The region every loaded list and the one being compiled share: three
/// million hashes, 24 MiB of address space, reserved (`usys.reserved`;
/// DESIGN, "Committed memory"). The worker commits it as a list is read
/// or compiled into it (`growBuild`) and gives back what lies past the
/// packed lists after each (`giveBack`), so the service is charged for
/// the lists it holds, not for the room (24 MiB at spawn until
/// 2026-12-21). A refused commit fails that list's load or fetch, said
/// in the log, and the lists already loaded keep answering. Lists of
/// two million entries and a rebuild of a smaller one fit; the status
/// says how full it is.
const region_entries = 3 << 20;
const max_lists = 24;
const max_clients = 32;
const default_interval_s: u64 = 86_400;
/// What a fetch that failed waits before the next try: five minutes,
/// doubling with each failure in a row, never past the list's interval.
const retry_first_s: u64 = 300;
const default_max_bytes: u64 = 64 << 20;
/// How long the network is waited on: a connection and its handshake,
/// then each read.
const connect_ms: u64 = 15_000;
const read_ms: u64 = 20_000;

var region: [region_entries]u64 align(4096) linksection(usys.reserved) = undefined;
var region_bits: [mosslib.commit.Region.bitsFor(region_entries * 8)]u64 = undefined;
var region_reg: ?mosslib.commit.Region = null;
/// Where the list being built starts (the worker's, as is the region).
var build_base: usize = 0;

/// The worker's: make region[build_base..build_base+entries] usable.
fn growBuild(entries: usize) bool {
    if (region_reg == null) region_reg = usys.reservedRegion(std.mem.sliceAsBytes(&region), &region_bits);
    region_reg.?.ensureLow((build_base + entries) * 8) catch |e| {
        warnf("sitecheck: no memory for {d} more entries ({s})", .{ entries, mosslib.commit.Region.refusalText(e) });
        return false;
    };
    return true;
}

/// The worker's, after a list is loaded or fetched: what lies past the
/// packed lists goes back (a step kept).
fn giveBack() void {
    const r = if (region_reg) |*r| r else return;
    lock();
    defer unlock();
    _ = r.trim(packed_end * 8, r.mem.len);
}
/// The loaded lists are packed in region[0..packed_end].
var packed_end: usize = 0;

// ------------------------------------------------------------- lists

const Src = struct {
    def: sl.Source = .{},
    /// Stable across removals of other lists: what the worker holds
    /// while it fetches.
    id: u32 = 0,
    loaded: bool = false,
    off: usize = 0,
    len: usize = 0,
    hdr: sl.Header = .{},
    /// Monotonic ms at which it is next fetched; 0: not scheduled.
    due_ms: u64 = 0,
    want_now: bool = false,
    fetching: bool = false,
    failures: u32 = 0,
    /// Fetches finished, whatever came of them; moves after the state
    /// they left is in place (a swap done, a 304 noted, a failure said).
    fetches: u32 = 0,
    checked_s: i64 = 0,
    err: [64]u8 = @splat(0),
    err_len: u8 = 0,

    fn setErr(s: *Src, msg: []const u8) void {
        s.err_len = @intCast(@min(msg.len, s.err.len));
        @memcpy(s.err[0..s.err_len], msg[0..s.err_len]);
    }
    fn interval(s: *const Src) u64 {
        return if (s.def.interval_s != 0) s.def.interval_s else table_interval_s;
    }
};

var srcs: [max_lists]Src = @splat(.{});
var n_srcs: usize = 0;
var next_id: u32 = 1;
var table_interval_s: u64 = default_interval_s;
var max_bytes: u64 = default_max_bytes;
/// The worker has read the table and the administrator's choices: until
/// then a question is "not loaded yet", never "no lists".
var ready = false;
/// The administrator changed something the worker must write down.
var settings_dirty = false;
/// Files of removed lists, for the worker to delete.
var doomed: [max_lists][sl.max_name]u8 = undefined;
var doomed_len: [max_lists]u8 = @splat(0);
var n_doomed: usize = 0;

var busy = std.atomic.Value(u32).init(0);
fn lock() void {
    while (busy.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) usys.yield();
}
fn unlock() void {
    busy.store(0, .release);
}

fn byId(id: u32) ?*Src {
    for (srcs[0..n_srcs]) |*s| if (s.id == id) return s;
    return null;
}

fn byName(name: []const u8) ?*Src {
    for (srcs[0..n_srcs]) |*s| if (std.mem.eql(u8, s.def.nameText(), name)) return s;
    return null;
}

/// Take a list's generation out of the region (lock held): the lists
/// after it move down.
fn dropBlock(s: *Src) void {
    if (!s.loaded) return;
    const end = s.off + s.len;
    std.mem.copyForwards(u64, region[s.off .. packed_end - s.len], region[end..packed_end]);
    for (srcs[0..n_srcs]) |*o| if (o.loaded and o.off > s.off) {
        o.off -= s.len;
    };
    packed_end -= s.len;
    s.loaded = false;
    s.off = 0;
    s.len = 0;
}

/// Swap in a generation built at region[at..at+n] (lock held): the old
/// one out, the new one moved down to the end of the packed lists.
fn installBlock(s: *Src, at: usize, n: usize, hdr: *const sl.Header) void {
    // The old generation sits among the packed lists, below `at`; taking
    // it out moves only those, never the array built past their end.
    dropBlock(s);
    std.mem.copyForwards(u64, region[packed_end .. packed_end + n], region[at .. at + n]);
    s.off = packed_end;
    s.len = n;
    s.loaded = true;
    s.hdr = hdr.*;
    packed_end += n;
}

fn wallS() i64 {
    const ms = usys.wallMs() orelse return 0;
    return @intCast(ms / 1000);
}

fn rand64() u64 {
    var b: [8]u8 = undefined;
    if (usys.getrandom(&b) != .ok) return usys.cycles();
    return std.mem.readInt(u64, &b, .little);
}

/// A day, give or take a tenth (an hour at most): machines that booted
/// together do not all ask a list's server in the same second.
fn jittered(s: u64) u64 {
    // u64: `@min` with a constant narrows its type to the constant's (a u12
    // here, and 2 * 3600 overflowed it: the first fetch's panic).
    const spread: u64 = @min(s / 10, 3600);
    if (spread == 0) return s * 1000;
    const r = rand64() % (2 * spread + 1);
    return (s - spread + r) * 1000;
}

// ----------------------------------------------------------- serving

const Client = struct { used: bool = false, badge: u64 = 0, va: u64 = 0, len: usize = 0 };
var clients: [max_clients]Client = @splat(.{});
/// Badge 0: the asking end init holds; 1: the control end. Registered
/// ends: even for asking, odd for control.
const control_badge: u64 = 1;
var next_ask_badge: u64 = 2;
var next_ctl_badge: u64 = 3;

fn isControl(badge: u64) bool {
    return badge & 1 == 1;
}

fn clientFor(badge: u64) ?*Client {
    for (&clients) |*c| if (c.used and c.badge == badge) return c;
    return null;
}

var serve_chan: u64 = 0;
var worker_bell: u64 = 0;

fn reply(rep: shared.SiteResp) void {
    _ = usys.replyTyped(shared.SiteResp, serve_chan, rep, 0);
}
fn replyErr(e: shared.SiteErr) void {
    reply(.{ .site_err = .{ .code = @intFromEnum(e) } });
}

fn statusOf(s: *const Src) shared.SiteListStatus {
    var r: shared.SiteListStatus = .{
        .format = @enumFromInt(@intFromEnum(s.def.format)),
        .category = @enumFromInt(@intFromEnum(s.def.category)),
        .state = if (!s.def.enabled) .off else if (s.loaded) .loaded else .none,
        .enabled = s.def.enabled,
        .custom = s.def.custom,
        .fetching = s.fetching,
        .failures = s.failures,
        .fetches = s.fetches,
        .checked_s = s.checked_s,
    };
    if (s.loaded) {
        r.entries = s.len;
        r.lines = s.hdr.lines;
        r.skipped = s.hdr.skipped;
        r.fetched_s = s.hdr.fetched_s;
    }
    if (s.def.enabled and s.due_ms != 0) {
        const now = usys.nowMs();
        r.next_s = wallS() + @as(i64, @intCast(if (s.due_ms > now) (s.due_ms - now) / 1000 else 0));
    }
    @memcpy(r.name[0..s.def.name_len], s.def.nameText());
    @memcpy(r.url[0..s.def.url_len], s.def.urlText());
    @memcpy(r.licence[0..s.def.licence_len], s.def.licenceText());
    @memcpy(r.last_error[0..s.err_len], s.err[0..s.err_len]);
    return r;
}

fn opCheck(c: *Client, len: u64) void {
    if (len == 0 or len > c.len or len > 4096) return replyErr(.bad);
    const buf: [*]u8 = @ptrFromInt(c.va);
    var t: sl.Target = .{ .host = "", .path = null };
    if (!t.parse(buf[0..len])) return replyErr(.bad);
    lock();
    defer unlock();
    if (!ready) return reply(.{ .unavailable = .{ .why = @intFromEnum(shared.SiteUnavailable.not_loaded_yet) } });
    var enabled: u64 = 0;
    var loaded: u64 = 0;
    for (srcs[0..n_srcs]) |*s| {
        if (!s.def.enabled) continue;
        enabled += 1;
        if (s.loaded) loaded += 1;
    }
    if (enabled == 0) return reply(.{ .unavailable = .{ .why = @intFromEnum(shared.SiteUnavailable.no_lists_enabled) } });
    if (loaded == 0) return reply(.{ .unavailable = .{ .why = @intFromEnum(shared.SiteUnavailable.not_loaded_yet) } });
    for (srcs[0..n_srcs], 0..) |*s, i| {
        if (!s.def.enabled or !s.loaded) continue;
        if (!sl.listed(&t, sl.matchOf(s.def.format), &s.hdr.key, region[s.off .. s.off + s.len])) continue;
        @memset(buf[0..32], 0);
        @memcpy(buf[0..s.def.name_len], s.def.nameText());
        const now = wallS();
        const age: u64 = if (now > s.hdr.fetched_s and s.hdr.fetched_s > 0) @intCast(now - s.hdr.fetched_s) else 0;
        return reply(.{ .listed = .{ .list = i, .category = @intFromEnum(s.def.category), .age_s = age } });
    }
    reply(.{ .clean = .{ .loaded = loaded, .enabled = enabled } });
}

fn opStatus(c: *Client, index: u64) void {
    if (c.len < shared.SiteListStatus.size) return replyErr(.no_buffer);
    lock();
    defer unlock();
    if (index >= n_srcs) return replyErr(.not_found);
    const st = statusOf(&srcs[index]);
    st.encode(@ptrFromInt(c.va));
    reply(.{ .status = .{ .n = n_srcs } });
}

fn opEnable(index: u64, on: bool) void {
    lock();
    defer unlock();
    if (index >= n_srcs) return replyErr(.not_found);
    const s = &srcs[index];
    if (s.def.enabled != on) {
        s.def.enabled = on;
        settings_dirty = true;
        if (on) {
            s.want_now = true;
        } else {
            dropBlock(s);
            s.due_ms = 0;
        }
        logf("sitecheck: {s} turned {s} by an administrator", .{ s.def.nameText(), if (on) "on" else "off" });
    }
    _ = usys.notifySignal(worker_bell, 2);
    reply(.ok);
}

fn opAdd(c: *Client) void {
    if (c.len < shared.SiteListDef.size) return replyErr(.no_buffer);
    const d = shared.SiteListDef.decode(@ptrFromInt(c.va)) orelse return replyErr(.bad);
    const t = shared.SiteListStatus.text;
    const made = sl.Source.make(t(&d.name), t(&d.url), @tagName(d.format), @tagName(d.category), t(&d.licence), "");
    var src = switch (made) {
        .ok => |x| x,
        .bad => |why| return replyErr(if (why == .not_https) .not_https else .bad),
    };
    src.custom = true;
    src.enabled = true;
    lock();
    defer unlock();
    if (byName(src.nameText()) != null) return replyErr(.exists);
    if (n_srcs == max_lists) return replyErr(.full);
    srcs[n_srcs] = .{ .def = src, .id = next_id, .want_now = true };
    next_id += 1;
    n_srcs += 1;
    settings_dirty = true;
    logf("sitecheck: {s} added by an administrator ({s}, {s}, {s})", .{ src.nameText(), src.urlText(), @tagName(src.format), @tagName(src.category) });
    _ = usys.notifySignal(worker_bell, 2);
    reply(.ok);
}

fn opRemove(index: u64) void {
    lock();
    defer unlock();
    if (index >= n_srcs) return replyErr(.not_found);
    const s = &srcs[index];
    if (!s.def.custom) return replyErr(.not_custom);
    dropBlock(s);
    if (n_doomed < max_lists) {
        @memcpy(doomed[n_doomed][0..s.def.name_len], s.def.nameText());
        doomed_len[n_doomed] = s.def.name_len;
        n_doomed += 1;
    }
    logf("sitecheck: {s} removed by an administrator", .{s.def.nameText()});
    std.mem.copyForwards(Src, srcs[index .. n_srcs - 1], srcs[index + 1 .. n_srcs]);
    n_srcs -= 1;
    settings_dirty = true;
    _ = usys.notifySignal(worker_bell, 2);
    reply(.ok);
}

fn opUpdate(index: u64) void {
    lock();
    defer unlock();
    if (index == shared.site_all) {
        for (srcs[0..n_srcs]) |*s| if (s.def.enabled) {
            s.want_now = true;
        };
    } else {
        if (index >= n_srcs) return replyErr(.not_found);
        srcs[index].want_now = true;
    }
    _ = usys.notifySignal(worker_bell, 2);
    reply(.ok);
}

fn serve() noreturn {
    while (true) {
        const r = usys.recvMsg(serve_chan);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) {
            if (clientFor(r.badge)) |c| {
                if (c.va != 0) _ = usys.shmUnmap(c.va);
                c.* = .{};
            }
            continue;
        }
        if (r.err != .ok) continue;
        const req = shared.decodeMsg(shared.SiteReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            replyErr(.bad);
            continue;
        };
        switch (req) {
            .register => {
                const ctl = isControl(r.badge);
                const badge = if (ctl) next_ctl_badge else next_ask_badge;
                const minted = usys.chanMint(serve_chan, badge);
                if (minted.err != .ok) {
                    replyErr(.full);
                    continue;
                }
                if (ctl) next_ctl_badge += 2 else next_ask_badge += 2;
                _ = usys.replyTyped(shared.SiteResp, serve_chan, .registered, minted.data[1]);
                // The reply copied the end; ours would keep the badge alive
                // and its client_dead would never come.
                _ = usys.capDrop(minted.data[1]);
            },
            .attach_buf => {
                if (r.cap == 0) {
                    replyErr(.bad);
                    continue;
                }
                const m = usys.shmMap(r.cap);
                _ = usys.capDrop(r.cap);
                if (m.err != .ok) {
                    replyErr(.no_buffer);
                    continue;
                }
                // Badges 0 and 1 are shared by everyone init gave them
                // to: a buffer is for a registered end only.
                if (r.badge <= control_badge) {
                    _ = usys.shmUnmap(m.data[0]);
                    replyErr(.denied);
                    continue;
                }
                const c = clientFor(r.badge) orelse for (&clients) |*x| {
                    if (!x.used) {
                        x.* = .{ .used = true, .badge = r.badge };
                        break x;
                    }
                } else {
                    _ = usys.shmUnmap(m.data[0]);
                    replyErr(.full);
                    continue;
                };
                if (c.va != 0) _ = usys.shmUnmap(c.va);
                c.va = m.data[0];
                c.len = m.data[1] * 4096;
                reply(.ok);
            },
            .check, .status, .add => {
                const c = clientFor(r.badge) orelse {
                    replyErr(.no_buffer);
                    continue;
                };
                switch (req) {
                    .check => |q| opCheck(c, q.len),
                    .status => |q| opStatus(c, q.index),
                    .add => if (isControl(r.badge)) opAdd(c) else replyErr(.denied),
                    else => unreachable,
                }
            },
            .enable => |q| if (isControl(r.badge)) opEnable(q.index, q.on != 0) else replyErr(.denied),
            .remove => |q| if (isControl(r.badge)) opRemove(q.index) else replyErr(.denied),
            .update => |q| if (isControl(r.badge)) opUpdate(q.index) else replyErr(.denied),
        }
    }
}

// ------------------------------------------------------------ the disk

var state_view: u64 = 0;
var state_buf: [*]u8 = undefined;
var conf_view: u64 = 0;
var conf_buf: [*]u8 = undefined;

/// lib/sitelist's file operations over the state folder.
const StateFs = struct {
    pub fn remove(_: StateFs, path: []const u8) void {
        _ = fsc.fsDelete(state_view, state_buf, path);
    }
    pub fn create(_: StateFs, path: []const u8) ?u64 {
        return switch (fsc.fsOpen(state_view, state_buf, path, 1)) {
            .fd => |f| f,
            .err => null,
        };
    }
    pub fn write(_: StateFs, fd: u64, off: usize, bytes: []const u8) bool {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = @min(bytes.len - done, shared.fs_max_io);
            if (!fsc.fsWriteAt(state_view, state_buf, fd, off + done, bytes[done .. done + n])) return false;
            done += n;
        }
        return true;
    }
    pub fn close(_: StateFs, fd: u64) void {
        fsc.fsClose(state_view, fd);
    }
    pub fn rename(_: StateFs, from: []const u8, to: []const u8) bool {
        return fsc.fsRename(state_view, state_buf, from, to);
    }
    pub fn sync(_: StateFs) bool {
        return fsc.fsSync(state_view);
    }
    /// One open per call: the loader reads a file front to back in a
    /// few large pieces, so the opens are few.
    pub fn read(_: StateFs, path: []const u8, off: usize, dst: []u8) ?usize {
        const fd = switch (fsc.fsOpen(state_view, state_buf, path, 0)) {
            .fd => |f| f,
            .err => return null,
        };
        defer fsc.fsClose(state_view, fd);
        var got: usize = 0;
        while (got < dst.len) {
            const want = @min(dst.len - got, shared.fs_max_io);
            const n = fsc.fsReadAt(state_view, fd, off + got, want) orelse return null;
            if (n == 0) break;
            @memcpy(dst[got .. got + n], state_buf[0..n]);
            got += n;
        }
        return got;
    }
};

// --------------------------------------------------------- settings

var text_buf: [32 << 10]u8 = undefined;
var parse_mem: [128 << 10]u8 = undefined;

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

/// The table of sources (`conf` view, the file the unit's data names).
fn readTable(name: []const u8) void {
    const text = fsc.readWhole(conf_view, conf_buf, name, &text_buf) orelse {
        warnf("sitecheck: no table of sources ({s}); no list can be enabled", .{name});
        return;
    };
    var fba = std.heap.FixedBufferAllocator.init(&parse_mem);
    var ctx: u8 = 0;
    var it = mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = @ptrCast(&ctx), .call = noHost });
    const v = it.parseData(text) catch {
        warnf("sitecheck: {s} is not data; no list can be enabled", .{name});
        return;
    };
    if (v != .record) return;
    if (v.record.get("interval")) |iv| if (iv == .int and iv.int > 0) {
        table_interval_s = @intCast(iv.int);
    };
    if (v.record.get("max_mb")) |mv| if (mv == .int and mv.int > 0 and mv.int < 4096) {
        max_bytes = @as(u64, @intCast(mv.int)) << 20;
    };
    const lists = v.record.get("lists") orelse return;
    if (lists != .list) return;
    for (lists.list) |item| {
        if (item != .record or n_srcs == max_lists) continue;
        switch (sl.Source.fromRecord(item.record)) {
            .ok => |src| {
                if (byName(src.nameText()) != null) continue;
                srcs[n_srcs] = .{ .def = src, .id = next_id };
                next_id += 1;
                n_srcs += 1;
            },
            .bad => |why| warnf("sitecheck: a source in {s} is refused: {t}", .{ name, why }),
        }
    }
}

const settings_name = "settings.msh";

/// The administrator's choices over the table (state/sitecheck/settings.msh):
/// lists turned on or off, and lists of their own.
fn readSettings() void {
    const text = fsc.readWhole(state_view, state_buf, settings_name, &text_buf) orelse return;
    var fba = std.heap.FixedBufferAllocator.init(&parse_mem);
    var ctx: u8 = 0;
    var it = mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = @ptrCast(&ctx), .call = noHost });
    const v = it.parseData(text) catch {
        warnf("sitecheck: {s} is not data; the table's defaults hold", .{settings_name});
        return;
    };
    if (v != .record) return;
    if (v.record.get("custom")) |cl| if (cl == .list) for (cl.list) |item| {
        if (item != .record or n_srcs == max_lists) continue;
        switch (sl.Source.fromRecord(item.record)) {
            .ok => |src0| {
                var src = src0;
                src.custom = true;
                if (byName(src.nameText()) != null) continue;
                srcs[n_srcs] = .{ .def = src, .id = next_id };
                next_id += 1;
                n_srcs += 1;
            },
            .bad => {},
        }
    };
    for ([_][]const u8{ "on", "off" }) |key| {
        const names = v.record.get(key) orelse continue;
        if (names != .list) continue;
        for (names.list) |nv| if (nv == .str) if (byName(nv.str)) |s| {
            s.def.enabled = std.mem.eql(u8, key, "on");
        };
    }
}

/// Written whole and renamed over the old, as the lists are.
fn writeSettings() void {
    var out: std.ArrayList(u8) = .empty;
    var fba = std.heap.FixedBufferAllocator.init(&parse_mem);
    const a = fba.allocator();
    lock();
    const ok = blk: {
        out.appendSlice(a, "# The administrator's choices over the table of sources, written by\n# the list service (Settings, or `site-list-enable` and its kin).\n{\n  on: [") catch break :blk false;
        var first = true;
        for (srcs[0..n_srcs]) |*s| if (!s.def.custom and s.def.enabled) {
            out.print(a, "{s}\"{s}\"", .{ if (first) "" else ", ", s.def.nameText() }) catch break :blk false;
            first = false;
        };
        out.appendSlice(a, "]\n  off: [") catch break :blk false;
        first = true;
        for (srcs[0..n_srcs]) |*s| if (!s.def.custom and !s.def.enabled) {
            out.print(a, "{s}\"{s}\"", .{ if (first) "" else ", ", s.def.nameText() }) catch break :blk false;
            first = false;
        };
        out.appendSlice(a, "]\n  custom: [\n") catch break :blk false;
        for (srcs[0..n_srcs]) |*s| if (s.def.custom) {
            out.print(a, "    {{ name: \"{s}\", url: \"{s}\", format: {t}, category: {t}, licence: \"{s}\", enabled: {} }}\n", .{ s.def.nameText(), s.def.urlText(), s.def.format, s.def.category, s.def.licenceText(), s.def.enabled }) catch break :blk false;
        };
        out.appendSlice(a, "  ]\n}\n") catch break :blk false;
        break :blk true;
    };
    settings_dirty = false;
    unlock();
    if (!ok) {
        warnf("sitecheck: the settings did not fit; not written", .{});
        return;
    }
    const tmp = "settings.new";
    _ = fsc.fsDelete(state_view, state_buf, tmp);
    const fd = switch (fsc.fsOpen(state_view, state_buf, tmp, 1)) {
        .fd => |f| f,
        .err => {
            warnf("sitecheck: the settings could not be written", .{});
            return;
        },
    };
    const w = (StateFs{}).write(fd, 0, out.items);
    fsc.fsClose(state_view, fd);
    if (!w or !fsc.fsRename(state_view, state_buf, tmp, settings_name) or !fsc.fsSync(state_view)) {
        warnf("sitecheck: the settings could not be written", .{});
        return;
    }
    logf("sitecheck: settings written ({d} bytes)", .{out.items.len});
}

// ----------------------------------------------------------- fetching

var net: netcmds.Net = undefined;
var compiler: sl.Compiler = undefined;
var head_buf: [http.max_head + 4096]u8 = undefined;
var head_mem: [24 << 10]u8 = undefined;
var body_buf: [16 << 10]u8 = undefined;
var url_buf: [sl.max_url]u8 = undefined;
var req_mem: [4 << 10]u8 = undefined;

const Fetched = union(enum) {
    /// Compiled into region[at..at+n].
    compiled: struct { n: usize, bytes: u64, etag_len: u8, modified_len: u8 },
    not_modified,
    failed: []const u8,
};
var new_etag: [128]u8 = undefined;
var new_modified: [64]u8 = undefined;
var fail_msg: [64]u8 = undefined;
/// How long the last compile's sort (and dropping of duplicates) took.
var last_sort_ms: u64 = 0;

fn failf(comptime fmt: []const u8, args: anytype) Fetched {
    return .{ .failed = std.fmt.bufPrint(&fail_msg, fmt, args) catch "failed" };
}

/// GET a list over https into the compiler, following up to three
/// redirects (to https only), with the loaded generation's validators.
fn fetchInto(s: *const Src, build_at: usize) Fetched {
    var url_len = s.def.url_len;
    @memcpy(url_buf[0..url_len], s.def.urlText());
    var hops: usize = 0;
    while (true) : (hops += 1) {
        const url = http.parseUrl(url_buf[0..url_len]) orelse return .{ .failed = "the URL does not parse" };
        if (!url.tls) return .{ .failed = "not https" };
        const name = if (s.def.tls_name_len > 0) s.def.tlsNameText() else url.host;
        const conn = switch (tlscmds.openFor(&net, url.host, url.port, name, connect_ms)) {
            .conn => |c| c,
            .failed => |m| return failf("connect: {s}", .{m}),
        };
        defer tlscmds.close(conn);
        var fba = std.heap.FixedBufferAllocator.init(&req_mem);
        const a = fba.allocator();
        var hdrs: [4]http.Header = undefined;
        var nh: usize = 0;
        hdrs[nh] = .{ .name = "User-Agent", .value = "moss-sitecheck/1" };
        nh += 1;
        hdrs[nh] = .{ .name = "Accept-Encoding", .value = "identity" };
        nh += 1;
        // Validators only for the source the loaded generation came from.
        if (s.loaded and hops == 0) {
            if (s.hdr.etag_len > 0) {
                hdrs[nh] = .{ .name = "If-None-Match", .value = s.hdr.etagText() };
                nh += 1;
            }
            if (s.hdr.modified_len > 0) {
                hdrs[nh] = .{ .name = "If-Modified-Since", .value = s.hdr.modifiedText() };
                nh += 1;
            }
        }
        var req: std.ArrayList(u8) = .empty;
        http.formatRequest(a, &req, "GET", url.path, url.host, hdrs[0..nh], "", false) catch return .{ .failed = "request too large" };
        if (tlscmds.sendAll(conn, req.items)) |m| return failf("send: {s}", .{m});

        // The head.
        var have: usize = 0;
        var hfba = std.heap.FixedBufferAllocator.init(&head_mem);
        const head = while (true) {
            hfba.reset();
            if (http.parseHead(hfba.allocator(), head_buf[0..have]) catch return .{ .failed = "a bad response head" }) |h| break h;
            if (have == head_buf.len) return .{ .failed = "a response head too large" };
            switch (tlscmds.recvSomeFor(conn, read_ms)) {
                .data => |d| {
                    const n = @min(d.len, head_buf.len - have);
                    @memcpy(head_buf[have .. have + n], d[0..n]);
                    have += n;
                },
                .closed => return .{ .failed = "closed before a response" },
                .timeout => return .{ .failed = "no response (timeout)" },
                .failed => |m| return failf("read: {s}", .{m}),
            }
        };
        if (head.status == 304) return .not_modified;
        if (head.status >= 300 and head.status < 400) {
            const loc = http.headerValue(head.headers, "location") orelse return failf("status {d} with no location", .{head.status});
            if (hops == 3) return .{ .failed = "too many redirects" };
            if (!std.mem.startsWith(u8, loc, "https://")) return .{ .failed = "redirected off https" };
            if (loc.len > url_buf.len) return .{ .failed = "a redirect too long" };
            @memcpy(url_buf[0..loc.len], loc);
            url_len = @intCast(loc.len);
            continue;
        }
        if (head.status != 200) return failf("status {d}", .{head.status});
        var etag_len: u8 = 0;
        var modified_len: u8 = 0;
        if (http.headerValue(head.headers, "etag")) |e| if (e.len <= new_etag.len) {
            @memcpy(new_etag[0..e.len], e);
            etag_len = @intCast(e.len);
        };
        if (http.headerValue(head.headers, "last-modified")) |m| if (m.len <= new_modified.len) {
            @memcpy(new_modified[0..m.len], m);
            modified_len = @intCast(m.len);
        };
        if (http.headerValue(head.headers, "content-encoding")) |ce| if (!std.ascii.eqlIgnoreCase(ce, "identity")) return failf("an encoded body ({s})", .{ce});
        var stream = switch (head.framing) {
            .length => |n| blk: {
                if (n > max_bytes) return failf("{d} bytes: larger than {d} MB", .{ n, max_bytes >> 20 });
                break :blk sl.BodyStream.ofLength(n);
            },
            .chunked => sl.BodyStream.chunked(),
            .none => sl.BodyStream.toClose(),
        };

        // The body, through the compiler, as it comes.
        build_base = build_at;
        compiler = sl.Compiler.initGrown(s.def.format, undefined, region[build_at..], growBuild);
        _ = usys.getrandom(&compiler.key);
        var bytes: u64 = 0;
        const rest = head_buf[head.len..have];
        @memcpy(body_buf[0..rest.len], rest);
        var pending = rest.len;
        while (true) {
            if (pending > 0) {
                const k = stream.take(body_buf[0..pending]);
                bytes += k;
                if (bytes > max_bytes) return failf("larger than {d} MB", .{max_bytes >> 20});
                compiler.feed(body_buf[0..k]);
                if (compiler.refused) return failf("no memory for more than {d} entries", .{compiler.n});
                if (compiler.overflow) return failf("more than the {d} entries there is room for", .{region_entries - build_at});
                pending = 0;
            }
            if (stream.bad) return .{ .failed = "a bad chunked body" };
            if (stream.done) break;
            switch (tlscmds.recvSomeFor(conn, read_ms)) {
                .data => |d| {
                    @memcpy(body_buf[0..d.len], d);
                    pending = d.len;
                },
                .closed => {
                    if (stream.mode == .close) break;
                    return .{ .failed = "the body was cut short" };
                },
                .timeout => return .{ .failed = "the body stalled (timeout)" },
                .failed => |m| return failf("read: {s}", .{m}),
            }
        }
        const t_sort = usys.nowMs();
        const n = compiler.finish();
        last_sort_ms = usys.nowMs() - t_sort;
        return .{ .compiled = .{ .n = n, .bytes = bytes, .etag_len = etag_len, .modified_len = modified_len } };
    }
}

var measure_keys: [4096]u64 = undefined;

/// How long a lookup takes in this list, measured once per install:
/// random keys (nearly all absent, the common case), cycles to ns.
fn measureLookup(s: *const Src) u64 {
    const tries = measure_keys.len;
    const keys = &measure_keys;
    var prng = std.Random.DefaultPrng.init(rand64());
    for (keys) |*k| k.* = prng.random().int(u64);
    const arr = region[s.off .. s.off + s.len];
    const t0 = usys.cycles();
    var hits: usize = 0;
    for (keys) |k| hits += @intFromBool(sl.contains(arr, k));
    const dt = usys.cycles() - t0;
    std.mem.doNotOptimizeAway(hits);
    const hz = usys.cycleHz();
    if (hz == 0) return 0;
    return @intCast(@as(u128, dt) * 1_000_000_000 / hz / tries);
}

/// One fetch of one list: compile past the packed lists, write the file,
/// swap it in. A failure leaves whatever is loaded answering.
fn update(id: u32) void {
    lock();
    const s0 = byId(id) orelse {
        unlock();
        return;
    };
    s0.fetching = true;
    s0.want_now = false;
    const build_at = packed_end;
    const snapshot = s0.*;
    unlock();

    const t0 = usys.nowMs();
    const got = fetchInto(&snapshot, build_at);
    defer giveBack();
    const t_fetch = usys.nowMs();
    const now_s = wallS();

    switch (got) {
        .failed => |m| {
            lock();
            defer unlock();
            const s = byId(id) orelse return;
            s.fetching = false;
            s.fetches +%= 1;
            s.failures += 1;
            s.setErr(m);
            const wait_s = @min(retry_first_s << @intCast(@min(s.failures - 1, 16)), s.interval());
            s.due_ms = usys.nowMs() + wait_s * 1000;
            if (s.loaded) {
                const age: u64 = if (now_s > s.hdr.fetched_s and s.hdr.fetched_s > 0) @intCast(now_s - s.hdr.fetched_s) else 0;
                warnf("sitecheck: {s}: fetch failed: {s}; the generation fetched {d} s ago keeps answering; next try in {d} s", .{ s.def.nameText(), m, age, wait_s });
            } else {
                warnf("sitecheck: {s}: fetch failed: {s}; nothing of it is loaded; next try in {d} s", .{ s.def.nameText(), m, wait_s });
            }
        },
        .not_modified => {
            lock();
            defer unlock();
            const s = byId(id) orelse return;
            s.fetching = false;
            s.fetches +%= 1;
            s.failures = 0;
            s.err_len = 0;
            s.checked_s = now_s;
            s.due_ms = usys.nowMs() + jittered(s.interval());
            logf("sitecheck: {s}: not modified (304); {d} entries keep answering", .{ s.def.nameText(), s.len });
        },
        .compiled => |c| {
            var hdr: sl.Header = .{ .count = c.n, .key = compiler.key, .format = snapshot.def.format, .category = snapshot.def.category, .fetched_s = now_s, .lines = compiler.lines, .skipped = compiler.skipped, .check = sl.arrayCheck(region[build_at .. build_at + c.n]) };
            hdr.setUrl(snapshot.def.urlText());
            hdr.setEtag(new_etag[0..c.etag_len]);
            hdr.setModified(new_modified[0..c.modified_len]);
            const t_compiled = usys.nowMs();
            const written = sl.writeList(StateFs{}, snapshot.def.nameText(), &hdr, region[build_at .. build_at + c.n]);
            const t_written = usys.nowMs();
            lock();
            const s = byId(id) orelse {
                unlock();
                return;
            };
            s.fetching = false;
            // Counted once the swap below is done (or the list was turned
            // off while it was fetched): the lock is held throughout, so
            // nobody sees the count move before the answers do.
            s.fetches +%= 1;
            if (!s.def.enabled) {
                // Turned off while it was fetched: kept on disk, not loaded.
                unlock();
                return;
            }
            const t_lock = usys.nowMs();
            installBlock(s, build_at, c.n, &hdr);
            const t_installed = usys.nowMs();
            s.failures = 0;
            s.err_len = 0;
            s.checked_s = now_s;
            s.due_ms = usys.nowMs() + jittered(s.interval());
            const ns = measureLookup(s);
            unlock();
            if (!written) warnf("sitecheck: {s}: the compiled list could not be written; it answers from memory until the next fetch", .{snapshot.def.nameText()});
            logf("sitecheck: {s}: {d} entries ({d} lines, {d} skipped, {d} bytes) fetched and compiled in {d} ms (the sort {d}), written in {d} ms ({d} bytes), swapped in {d} ms; a lookup {d} ns", .{ snapshot.def.nameText(), c.n, compiler.lines, compiler.skipped, c.bytes, t_compiled - t0, last_sort_ms, t_written - t_compiled, sl.header_size + c.n * 8, t_installed - t_lock, ns });
            logf("sitecheck: {s}: in memory {d} bytes ({d} of {d} entries of room in use); the worker's stack has been {d} KB deep", .{ snapshot.def.nameText(), c.n * 8, packed_end, region_entries, stackHighWater() >> 10 });
            _ = t_fetch;
        },
    }
}

/// At start: each enabled list's file, if it verifies, answers at once;
/// its next fetch is when its interval since that fetch runs out.
fn loadAll() void {
    var i: usize = 0;
    while (true) : (i += 1) {
        lock();
        if (i >= n_srcs) {
            unlock();
            break;
        }
        const s0 = &srcs[i];
        const name_copy = s0.def;
        const enabled = s0.def.enabled;
        const build_at = packed_end;
        const id = s0.id;
        unlock();
        // A temp file left by an update a crash cut off.
        var tb: [sl.max_name + 8]u8 = undefined;
        _ = fsc.fsDelete(state_view, state_buf, sl.fileName(&tb, name_copy.nameText(), true));
        if (!enabled) continue;
        const t0 = usys.nowMs();
        build_base = build_at;
        const hdr = sl.readList(StateFs{}, name_copy.nameText(), region[build_at..], growBuild);
        defer giveBack();
        const now_s = wallS();
        lock();
        defer unlock();
        const s = byId(id) orelse continue;
        // Turned off while its file was read (an administrator at the
        // first moment of the service): it stays off, unloaded.
        if (!s.def.enabled) continue;
        if (hdr) |h| {
            installBlock(s, build_at, @intCast(h.count), &h);
            const age: u64 = if (now_s > h.fetched_s and h.fetched_s > 0) @intCast(now_s - h.fetched_s) else 0;
            const left = if (age >= s.interval()) 0 else s.interval() - age;
            s.due_ms = usys.nowMs() + if (left == 0) 5_000 + rand64() % 25_000 else jittered(left);
            logf("sitecheck: {s}: {d} entries loaded in {d} ms, fetched {d} s ago", .{ s.def.nameText(), h.count, usys.nowMs() - t0, age });
        } else {
            s.want_now = true;
        }
    }
}

fn deleteDoomed() void {
    while (true) {
        lock();
        if (n_doomed == 0) {
            unlock();
            return;
        }
        n_doomed -= 1;
        var nb: [sl.max_name]u8 = undefined;
        const n = doomed_len[n_doomed];
        @memcpy(nb[0..n], doomed[n_doomed][0..n]);
        unlock();
        var fb: [sl.max_name + 8]u8 = undefined;
        _ = fsc.fsDelete(state_view, state_buf, sl.fileName(&fb, nb[0..n], false));
        _ = fsc.fsSync(state_view);
    }
}

/// The worker's stack. It shakes hands over TLS, which alone needs more
/// than 120 KB (guipage.zig's lesson): measured, a fetch takes 240 KB of
/// it, so the first 64 KB would have run off the array into the globals
/// below it. Painted at start; each fetch's log line says how deep it
/// has been.
const worker_stack_size = 384 << 10;
const stack_paint: u8 = 0xa5;
var worker_stack: [worker_stack_size]u8 align(16) = undefined;

fn stackHighWater() usize {
    var i: usize = 0;
    while (i < worker_stack.len and worker_stack[i] == stack_paint) : (i += 1) {}
    return worker_stack.len - i;
}
var table_file: [64]u8 = undefined;
var table_file_len: usize = 0;

fn worker(_: u64) callconv(.c) void {
    loadAll();
    var enabled: usize = 0;
    lock();
    for (srcs[0..n_srcs]) |*s| enabled += @intFromBool(s.def.enabled);
    unlock();
    logf("sitecheck: up: {d} list(s) in the table, {d} enabled; room for {d} entries", .{ n_srcs, enabled, region_entries });
    // A second's tick, and bit 2 for "something to do now".
    _ = usys.timerArm(worker_bell, usys.msToTicks(1000), 1);
    while (true) {
        if (settings_dirty) writeSettings();
        deleteDoomed();
        // The next list to fetch: asked for now, or due.
        lock();
        const now = usys.nowMs();
        var pick: ?u32 = null;
        for (srcs[0..n_srcs]) |*s| {
            if (!s.def.enabled or s.fetching) continue;
            if (s.want_now or (s.due_ms != 0 and s.due_ms <= now)) {
                pick = s.id;
                break;
            }
        }
        unlock();
        if (pick) |id| {
            update(id);
            continue;
        }
        _ = usys.notifyWait(worker_bell);
    }
}

export fn umain(log_h: u64, chan_h: u64, _: u64, _: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const control = usys.chanMint(chan_h, control_badge);
    if (control.err != .ok) usys.exit(185);
    const setup = boot.takeExport(chan_h, control.data[1]);
    _ = usys.capDrop(control.data[1]);
    serve_chan = chan_h;

    if (!setup.has(.net) or !setup.has(.view) or !setup.has(.assets) or !setup.has(.conf)) {
        warnf("sitecheck: needs a network view, its state folder, the assets and its table; it answers \"not loaded\" to everything", .{});
    } else {
        net = netcmds.Net.init(setup.cap(.net));
        state_view = setup.cap(.view);
        state_buf = @ptrFromInt(fsc.attachBuf(state_view).va);
        conf_view = setup.cap(.conf);
        conf_buf = @ptrFromInt(fsc.attachBuf(conf_view).va);
        const assets = setup.cap(.assets);
        tlscmds.setRootsAssetsView(assets, @ptrFromInt(fsc.attachBuf(assets).va));
        // The unit's data names the table: `{ table: lists.msh }`.
        var name: []const u8 = "lists.msh";
        var fba = std.heap.FixedBufferAllocator.init(&parse_mem);
        var ctx: u8 = 0;
        var it = mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = @ptrCast(&ctx), .call = noHost });
        if (it.parseData(setup.data())) |v| {
            if (v == .record) if (v.record.get("table")) |t| if (t == .str and t.str.len <= table_file.len) {
                name = t.str;
            };
        } else |_| {}
        @memcpy(table_file[0..name.len], name);
        table_file_len = name.len;
        // The table and the administrator's choices before the first
        // question: "not loaded yet" is about lists, never about whether
        // there are any.
        readTable(table_file[0..table_file_len]);
        readSettings();
        ready = true;
        const nc = usys.notifyCreate();
        if (nc.err != .ok) usys.exit(186);
        worker_bell = nc.data[0];
        @memset(&worker_stack, stack_paint);
        if (usys.threadCreate(worker, 0, &worker_stack) != .ok) usys.exit(187);
    }
    serve();
}
