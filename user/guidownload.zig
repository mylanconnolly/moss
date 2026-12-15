//! Downloads for the GUI runtime: a download is a job of the window's
//! own broker, beside its pages and its window, never a turn of the
//! window's `update`.
//!
//! Who does what. The bytes are fetched by the broker that already
//! fetches for the window's pages (`webhost`, over this program's
//! network view, its trust roots and its policy: `http`/`https` only,
//! ten redirects, the 10 s stall), through a broker client of the
//! job's own, whose limit is a download's (`dl.max_bytes`, 4 GB) and
//! not a page's 24 MB: nothing holds a download whole. They are written
//! by the session's document broker (`filepicker`), to the one file the
//! user chose in its Save dialog, a part at a time, as bytes (a
//! download is whatever the server sent; the broker checks a document's
//! parts as text, and a download says it is not one): the job holds a
//! selected-document endpoint (`Document`), the same authority
//! `save-as` holds, and the broker stages the parts beside the chosen
//! name and renames them over it with the last (`begin_as`), so a
//! download stopped anywhere leaves no file under that name. Neither
//! this program nor the network broker gains a view of the user's
//! files for it.
//!
//! How the window stays live. Each job runs on a thread of its own in
//! this domain (three at most), started with the first job in its slot
//! and kept, sleeping on a notification between jobs. The network is
//! touched only under the host's lock and only for what is to hand
//! (`brokerReadReady`), so a slow server holds nobody up; the Save
//! dialog's wait and every part's write are outside the lock. What a
//! job says — its state, its bytes so far — is kept in its slot, and
//! the GUI loop takes it on a tick as an event for the app (`take`),
//! coalesced: a slot has at most one report waiting, progress at most
//! every half second, and an ending is never lost.
//!
//! A job ends with the window: closing it cancels what is under way
//! (`stopAll`), and the program's end takes the threads; the document
//! broker removes the staging file of a writer that is gone.
const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const usys = @import("usys.zig");
const webhost = @import("webhost.zig");
const guipage = @import("guipage.zig");
const pickcmds = @import("pickcmds.zig");
const Document = @import("document.zig").Client;
const dl = mosslib.download;

/// Downloads under way at once: each holds a thread, a broker client
/// and a document buffer, and they share one network stack and one
/// Save dialog. A fourth is refused with a sentence.
pub const max_jobs = 3;

/// What a job sends the document broker at a time (at most its buffer,
/// 256 KiB): small enough that the bytes reach the disk as they come.
const part_bytes: usize = 64 << 10;
/// How a download's parts are saved: as bytes, cut anywhere. The kind
/// is this code's, never a page's or a server's to choose.
const save_kind: dl.Kind = .bytes;
/// How often a job's bytes alone are worth an event for the app, and a
/// line in the log.
const progress_every_ms: u64 = 500;
const log_every_ms: u64 = 2000;
/// A job with nothing to read sleeps this long, outside the lock.
const idle_wait_ms: u64 = 20;
/// A body that sends nothing for this long has failed (the broker's
/// own stall limit for a page's read).
const stall_ms: u64 = 10_000;
/// The job's thread stack: a TLS handshake runs on it (over 120 KB;
/// the page thread's lesson), mapped with its slot, never static.
const stack_bytes: usize = 256 << 10;

pub const State = enum {
    idle,
    /// The Save dialog is up.
    asking,
    fetching,
    saved,
    failed,
    cancelled,

    fn ended(s: State) bool {
        return s == .idle or s == .saved or s == .failed or s == .cancelled;
    }
};

const Slot = struct {
    lock: webhost.Lock = .{},
    /// The job's number (its id is "d" and this); 0 for a slot never used.
    serial: u64 = 0,
    url: [2048]u8 = undefined,
    url_len: usize = 0,
    /// A job handed to the thread and not yet taken up.
    pending: bool = false,
    cancel: std.atomic.Value(bool) = .init(false),
    state: State = .idle,
    got: u64 = 0,
    total: ?u64 = null,
    /// The suggested name, then the one the user chose.
    name: [256]u8 = undefined,
    name_len: usize = 0,
    /// The ending's sentence.
    msg: [160]u8 = undefined,
    msg_len: usize = 0,
    /// Changes made, and the last change the app was told of (with its
    /// state and when): a report is waiting while they differ.
    seq: u64 = 0,
    told: u64 = 0,
    told_state: State = .idle,
    told_ms: u64 = 0,
    /// The thread: its wake-up, and the mapped region holding its
    /// broker client and its stack.
    notif: u64 = 0,
    region: u64 = 0,
    up: bool = false,

    fn client(s: *Slot) *webhost.Client {
        return @ptrFromInt(s.region);
    }
};

var slots: [max_jobs]Slot = @splat(.{});
var next_serial: u64 = 1;
var log_h: u64 = 0;
/// Where the next `take` starts, so no slot's news starves another's.
var take_from: usize = 0;

pub fn setup(log: u64) void {
    log_h = log;
}

const client_bytes = std.mem.alignForward(usize, @sizeOf(webhost.Client), 4096);
const region_pages = (client_bytes + stack_bytes) / 4096;

fn ensureThread(i: usize) bool {
    const s = &slots[i];
    if (s.up) return true;
    if (s.notif == 0) {
        const n = usys.notifyCreate();
        if (n.err != .ok) return false;
        s.notif = n.data[0];
    }
    if (s.region == 0) {
        const sh = usys.shmCreate(region_pages);
        if (sh.err != .ok) return false;
        const m = usys.shmMap(sh.data[0]);
        _ = usys.capDrop(sh.data[0]); // the mapping keeps its own ref
        if (m.err != .ok) return false;
        s.region = m.data[0];
    }
    const stack = @as([*]u8, @ptrFromInt(s.region + client_bytes))[0..stack_bytes];
    if (usys.threadCreate(run, i, stack) != .ok) return false;
    s.up = true;
    return true;
}

pub const Started = union(enum) { id: u64, refused: []const u8 };

/// Start a download of `url`: the Save dialog first, then the bytes.
/// Answers at once with the job's number, or why not in a sentence.
pub fn start(url: []const u8) Started {
    if (pickcmds.picker == 0) return .{ .refused = "This program has no Save dialog, so it cannot save a download." };
    if (!guipage.hostReady()) return .{ .refused = "The browser's broker is not running yet; load a page first." };
    if (url.len == 0 or url.len > slots[0].url.len) return .{ .refused = "That address is too long to download." };
    var free: ?usize = null;
    for (&slots, 0..) |*s, i| {
        s.lock.acquire();
        const ok = s.state.ended() and s.told == s.seq and !s.pending;
        s.lock.release();
        if (ok) {
            free = i;
            break;
        }
    }
    const i = free orelse return .{ .refused = "Three downloads are running; wait for one, or cancel one." };
    if (!ensureThread(i)) return .{ .refused = "The browser could not start a download (no memory for its thread)." };
    const s = &slots[i];
    s.lock.acquire();
    s.serial = next_serial;
    next_serial += 1;
    @memcpy(s.url[0..url.len], url);
    s.url_len = url.len;
    s.name_len = dl.suggestName(url, &s.name).len;
    s.msg_len = 0;
    s.got = 0;
    s.total = null;
    s.cancel.store(false, .release);
    s.state = .asking;
    s.seq +%= 1;
    s.pending = true;
    const serial = s.serial;
    s.lock.release();
    webhost.logf(log_h, "download d{d}: started for {s}", .{ serial, url[0..@min(url.len, 160)] });
    _ = usys.notifySignal(s.notif, 1);
    return .{ .id = serial };
}

/// Ask job `serial` to stop: it removes what it staged and ends
/// "cancelled". False when no such job is under way. A job whose Save
/// dialog is up stops when the dialog closes.
pub fn cancel(serial: u64) bool {
    for (&slots) |*s| {
        s.lock.acquire();
        const hit = s.serial == serial and !s.state.ended();
        s.lock.release();
        if (hit) {
            s.cancel.store(true, .release);
            return true;
        }
    }
    return false;
}

/// Whether a job is under way or has news the app has not had: the GUI
/// loop keeps ticking while one has.
pub fn live() bool {
    for (&slots) |*s| {
        s.lock.acquire();
        const l = !s.state.ended() or s.told != s.seq;
        s.lock.release();
        if (l) return true;
    }
    return false;
}

/// What a job said, for the app's `update`.
pub const Event = struct {
    id: [24]u8 = undefined,
    id_len: usize = 0,
    state: State = .idle,
    got: u64 = 0,
    total: ?u64 = null,
    name: [256]u8 = undefined,
    name_len: usize = 0,
    msg: [160]u8 = undefined,
    msg_len: usize = 0,

    pub fn idText(e: *const Event) []const u8 {
        return e.id[0..e.id_len];
    }
    pub fn nameText(e: *const Event) []const u8 {
        return e.name[0..e.name_len];
    }
    pub fn msgText(e: *const Event) []const u8 {
        return e.msg[0..e.msg_len];
    }
};

/// The next report the app should have, if any (the GUI loop asks on
/// each tick): a change of state at once, bytes alone at most every
/// `progress_every_ms`.
pub fn take() ?Event {
    const now = usys.nowMs();
    var k: usize = 0;
    while (k < max_jobs) : (k += 1) {
        const i = (take_from + k) % max_jobs;
        const s = &slots[i];
        s.lock.acquire();
        defer s.lock.release();
        if (s.told == s.seq) continue;
        if (s.state == s.told_state and !dl.progressDue(s.told_ms, now, progress_every_ms)) continue;
        var e: Event = .{ .state = s.state, .got = s.got, .total = s.total, .name_len = s.name_len, .msg_len = s.msg_len };
        e.id_len = if (std.fmt.bufPrint(&e.id, "d{d}", .{s.serial})) |t| t.len else |_| 0;
        @memcpy(e.name[0..s.name_len], s.name[0..s.name_len]);
        @memcpy(e.msg[0..s.msg_len], s.msg[0..s.msg_len]);
        s.told = s.seq;
        s.told_state = s.state;
        s.told_ms = now;
        take_from = (i + 1) % max_jobs;
        return e;
    }
    return null;
}

/// The window is closing: every job under way is cancelled, and those
/// not waiting on the Save dialog are given a moment to remove what
/// they staged (a dialog's job ends with the program; the document
/// broker drops a staging file whose writer is gone, and a dialog
/// whose asker is gone writes nothing).
pub fn stopAll() void {
    var any = false;
    for (&slots) |*s| {
        s.lock.acquire();
        const under_way = !s.state.ended() or s.pending;
        s.lock.release();
        if (under_way) {
            s.cancel.store(true, .release);
            any = true;
        }
    }
    if (!any) return;
    var waited: u64 = 0;
    while (waited < 3000) : (waited += 20) {
        var busy = false;
        for (&slots) |*s| {
            s.lock.acquire();
            if (s.state == .fetching or s.pending) busy = true;
            s.lock.release();
        }
        if (!busy) break;
        usys.sleepMs(20);
    }
}

// ------------------------------------------------------------ the job

fn run(arg: u64) callconv(.c) void {
    const s = &slots[@intCast(arg)];
    while (true) {
        _ = usys.notifyWait(s.notif);
        s.lock.acquire();
        const go = s.pending;
        s.pending = false;
        s.lock.release();
        if (go) job(s);
    }
}

fn setState(s: *Slot, state: State) void {
    s.lock.acquire();
    s.state = state;
    s.seq +%= 1;
    s.lock.release();
}

fn finish(s: *Slot, state: State, comptime fmt: []const u8, args: anytype) void {
    s.lock.acquire();
    s.msg_len = if (std.fmt.bufPrint(&s.msg, fmt, args)) |t| t.len else |_| 0;
    s.state = state;
    s.seq +%= 1;
    const serial = s.serial;
    const msg = s.msg[0..s.msg_len];
    s.lock.release();
    webhost.logf(log_h, "download d{d}: {s}: {s}", .{ serial, @tagName(state), msg });
}

/// The document broker's refusal, as the end of "Not saved: …".
fn docSentence(e: anyerror) []const u8 {
    return switch (e) {
        error.NotText => "the file is not UTF-8 text.",
        error.ReadOnly => "that place is read-only.",
        error.DiskFull => "there is no room left for it where it was being saved, and nothing of it was kept.",
        error.NotFile => "that name is a folder.",
        error.InvalidPath => "that name cannot be used.",
        error.DocumentBusy => "the Save dialog is busy; try again.",
        error.SaveUncertain => "the file was written, but the disk did not confirm it.",
        error.FileTooLarge => "a part was too large for the Save dialog's broker.",
        else => "the Save dialog's broker refused it.",
    };
}

fn job(s: *Slot) void {
    const serial = s.serial;
    const url = s.url[0..s.url_len];
    var tag_buf: [24]u8 = undefined;
    const tag = std.fmt.bufPrint(&tag_buf, "download d{d}", .{serial}) catch "download";
    var doc = Document.init(pickcmds.picker) catch return finish(s, .failed, "Not saved: the Save dialog is not available.", .{});
    defer doc.deinit();
    // The user names the file first; nothing is fetched for a dialog
    // that is cancelled.
    var suggest: [64]u8 = undefined;
    const chosen = doc.beginAs(dl.suggestName(url, &suggest), switch (save_kind) {
        .bytes => .bytes,
        .text => .text,
    }) catch |e| return finish(s, .failed, "Not saved: {s}", .{docSentence(e)});
    if (!chosen) return finish(s, .cancelled, "Not saved: the Save dialog was cancelled.", .{});
    s.lock.acquire();
    s.name_len = @min(doc.title().len, s.name.len);
    @memcpy(s.name[0..s.name_len], doc.title()[0..s.name_len]);
    s.lock.release();
    if (s.cancel.load(.acquire)) {
        doc.abandon();
        return finish(s, .cancelled, "Cancelled.", .{});
    }
    setState(s, .fetching);

    // The broker opens it as it opens a page's resource: the same
    // policy, redirects and trust roots.
    const h = &guipage.host;
    const c = s.client();
    c.* = .{ .limit = dl.max_bytes };
    h.broker_lock.acquire();
    const opened = h.brokerOpen(c, url, false, "", tag);
    var status: u64 = 0;
    var refused: ?shared.web.RefuseCode = null;
    switch (opened) {
        .refused => |code| refused = code,
        .opened => |o| status = o.status,
    }
    const total = webhost.Host.openLength(c);
    if (refused == null and (status < 200 or status > 299)) h.brokerCancel(c);
    h.broker_lock.release();
    if (refused) |code| {
        doc.abandon();
        return finish(s, .failed, "Not saved: {s}", .{dl.refusalSentence(@tagName(code))});
    }
    if (status < 200 or status > 299) {
        doc.abandon();
        h.broker_lock.acquire();
        h.dropParked(c);
        h.broker_lock.release();
        return finish(s, .failed, "Not saved: the site answered {d}.", .{status});
    }
    s.lock.acquire();
    s.total = total;
    s.seq +%= 1;
    s.lock.release();
    webhost.logf(log_h, "download d{d}: saving as {s}, {d} bytes coming", .{ serial, doc.title(), total orelse 0 });

    const buf = doc.buffer();
    var have: usize = 0; // bytes in buf not yet sent
    var got: u64 = 0;
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var last_bytes = usys.nowMs();
    var last_log = last_bytes;
    while (true) {
        if (s.cancel.load(.acquire)) {
            h.broker_lock.acquire();
            h.brokerCancel(c);
            h.dropParked(c);
            h.broker_lock.release();
            doc.abandon();
            return finish(s, .cancelled, "Cancelled after {d} bytes.", .{got});
        }
        h.broker_lock.acquire();
        const r = h.brokerReadReady(c, buf[have..part_bytes], tag);
        if (r.end != .more) h.dropParked(c);
        h.broker_lock.release();
        if (r.end == .failed) {
            doc.abandon();
            if (c.over) return finish(s, .failed, "Not saved: {s}", .{dl.too_large});
            return finish(s, .failed, "Not saved: the connection failed after {d} bytes.", .{got});
        }
        const now = usys.nowMs();
        if (r.len > 0) {
            sha.update(buf[have .. have + r.len]);
            have += r.len;
            got += r.len;
            last_bytes = now;
            s.lock.acquire();
            s.got = got;
            s.seq +%= 1;
            s.lock.release();
        }
        const done = r.end == .done;
        if (done or have == part_bytes) {
            // A bytes part is cut anywhere; a text part never inside a
            // character (the broker checks it). The last takes the rest.
            const n = if (done) have else dl.partCut(save_kind, buf[0..have]);
            doc.appendBuffered(n, done) catch |e| {
                // The broker removed its staging file with the refusal.
                return finish(s, .failed, "Not saved: {s}", .{docSentence(e)});
            };
            std.mem.copyForwards(u8, buf[0 .. have - n], buf[n..have]);
            have -= n;
            if (done) break;
        } else if (r.len == 0) {
            if (now - last_bytes >= stall_ms) {
                h.broker_lock.acquire();
                h.brokerCancel(c);
                h.dropParked(c);
                h.broker_lock.release();
                doc.abandon();
                return finish(s, .failed, "Not saved: the site sent nothing for {d} seconds.", .{stall_ms / 1000});
            }
            usys.sleepMs(idle_wait_ms);
        }
        if (now - last_log >= log_every_ms) {
            last_log = now;
            webhost.logf(log_h, "download d{d} progress: {d} of {d} bytes", .{ serial, got, total orelse 0 });
        }
    }
    var sum: [32]u8 = undefined;
    sha.final(&sum);
    const hex = std.fmt.bytesToHex(sum, .lower);
    webhost.logf(log_h, "download d{d}: saved as {s}, {d} bytes, sha256 {s}", .{ serial, doc.title(), got, &hex });
    finish(s, .saved, "Saved as {s}.", .{doc.title()});
}
