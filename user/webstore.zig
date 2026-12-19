//! What sites keep in the browser, owned by the page host (DESIGN.md
//! "Site storage and the cookie jar, owned by the host"): every origin's
//! `localStorage`, every tab's `sessionStorage`, the `storage` events
//! between a host's pages, and the cookie jar. A page never holds any
//! of it: it asks over its one channel, operation by operation, and the
//! host answers for the origin of the document it served that page
//! (`webhost.Host.docOrigin`), never for one the page names.
//!
//! Memory. One block of the host program's memory, mapped the first
//! time a page touches storage or the jar (`ensure`), holds this record
//! and a heap (`heapalloc`) everything here is cut from: 24 MB, or less
//! when the program's budget refuses it (the size taken is logged).
//! Loaded origins past three quarters of the heap, or past
//! `max_loaded`, are dropped from memory least recently used first —
//! written to their files first, never lost; an origin is read again on
//! its next touch. A `setItem` that finds no room even then throws
//! `QuotaExceededError`, as one past its origin's 5 MB does.
//!
//! The disk. `localStorage` lives under the browser's own view
//! (`state/browser`), one log file per origin in the window's `storage`
//! folder, named by a hash of the origin and holding the origin in its
//! header (lib/web/sitestore.zig). A change is appended to its origin's
//! pending records in memory, and `setItem` returns; the records reach
//! the file when a page next waits for a command, a second after the
//! change at the latest, and before a page or the host goes. A file
//! whose garbage outgrows its live records is compacted: a snapshot
//! written to `<hash>.new` and renamed over `<hash>.dat`. The folder is
//! bounded at `disk_limit` (64 MB) of files: past it, a write that
//! would grow a site's data is refused with `QuotaExceededError`, and
//! nothing of any site is deleted to make room. The cookie jar's
//! persistent cookies are `cookies.dat` beside the folder, written
//! whole to `cookies.new` and renamed, two seconds after a change and
//! when the host goes; session cookies are never written.
//!
//! Locks. `lock` covers everything here; the serving thread takes it
//! holding the host's, a fetch worker holding none. Nothing else is
//! taken under it: it is a leaf.
const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const usys = @import("usys.zig");
const fsc = @import("fsclient.zig");
const webhost = @import("webhost.zig");
const sitestore = mosslib.web.sitestore;
const cookies = mosslib.web.cookies;
const heapalloc = mosslib.heapalloc;
const wire = shared.web;

pub const disk_limit: u64 = 64 << 20;
/// A heap's sizes tried, largest first: one shared-memory buffer may be
/// 2,250 pages at most (the kernel's `shm_max_pages`), so 24 MB is
/// three heaps of 8, mapped as they are needed — an origin's items all
/// in one of them.
const heap_sizes = [_]usize{ 8 << 20, 4 << 20, 2 << 20 };
pub const max_heaps = 3;
pub const max_loaded = 48;
/// Pending storage events a page may have waiting; past it the oldest go.
const max_events = 16;
const flush_after_ms: u64 = 1000;
const jar_after_ms: u64 = 2000;
/// A file whose length passes twice its snapshot's (and this) is
/// compacted at its next write.
const compact_slack: u64 = 64 << 10;

/// The browser's third-party cookie setting (Settings, Privacy and
/// security): a cookie in a cross-site context — a subresource or a
/// script's request whose site is not the top-level document's — is
/// blocked (the default, as current browsers do), or every cookie is,
/// or none is.
pub const CookiePolicy = enum(u8) {
    block_third = 0,
    block_all = 1,
    allow = 2,

    pub fn parse(s: []const u8) CookiePolicy {
        if (std.mem.eql(u8, s, "block-all")) return .block_all;
        if (std.mem.eql(u8, s, "allow")) return .allow;
        return .block_third;
    }
    pub fn word(p: CookiePolicy) []const u8 {
        return switch (p) {
            .block_third => "block-third-party",
            .block_all => "block-all",
            .allow => "allow-all",
        };
    }
};

const Origin = struct {
    name: []u8,
    /// The heap its items and pending records are cut from.
    hp: u8 = 0,
    store: sitestore.Store = .{},
    /// Bytes of its file (0: none yet) and whether one exists.
    file_len: u64 = 0,
    on_disk: bool = false,
    /// Records waiting to be appended.
    pending: std.ArrayListUnmanaged(u8) = .empty,
    /// The next write is a snapshot (the pending records were dropped
    /// for being larger than the data, or the file must be rewritten).
    snapshot: bool = false,
    last_use: u64 = 0,
    dirty_ms: u64 = 0,
};

const Session = struct {
    page: u8,
    badge: u64,
    name: []u8,
    store: sitestore.Store = .{},
};

const Event = struct {
    page: u8,
    url: []u8,
    key: ?[]u8,
    old: ?[]u8,
    new: ?[]u8,
};

pub const Sites = struct {
    lock: webhost.Lock = .{},
    /// The first heap (this record's block's): names, the jar, events,
    /// sessions, a value being sent in pieces, and origins' items.
    heap: heapalloc.Allocator,
    /// Every heap, the first included; the others each the start of a
    /// block of its own (null: not mapped yet, or refused).
    heaps: [max_heaps]?*heapalloc.Allocator = @splat(null),
    heap_refused: bool = false,
    log: u64,
    /// The view the files live in (the browser's own, derived with a
    /// buffer of this record's: the window's interpreter uses the other)
    /// and the storage folder under it; 0: memory only.
    view: u64 = 0,
    buf: [*]u8 = undefined,
    dir: [128]u8 = undefined,
    dir_len: usize = 0,
    dir_made: bool = false,
    origins: std.ArrayListUnmanaged(*Origin) = .empty,
    sessions: std.ArrayListUnmanaged(*Session) = .empty,
    events: std.ArrayListUnmanaged(Event) = .empty,
    /// A page's value being sent in pieces (`set_more`).
    stage: [webhost.max_pages]std.ArrayListUnmanaged(u8) = @splat(.empty),
    disk_total: u64 = 0,
    disk_known: bool = false,
    jar: cookies.Jar,
    jar_loaded: bool = false,
    jar_dirty_ms: u64 = 0,
    policy: CookiePolicy = .block_third,
    said_full: bool = false,
    said_kept: bool = false,

    fn a(s: *Sites) std.mem.Allocator {
        return s.heap.allocator();
    }

    /// The allocator an origin's items live in.
    fn oa(s: *Sites, o: *const Origin) std.mem.Allocator {
        return s.heaps[o.hp].?.allocator();
    }

    fn dirText(s: *const Sites) []const u8 {
        return s.dir[0..s.dir_len];
    }
};

/// The host's site data, made on first need; null when no memory could
/// be had (said once). Any thread.
pub fn ensure(h: *webhost.Host) ?*Sites {
    if (h.sites) |s| return s;
    h.sites_lock.acquire();
    defer h.sites_lock.release();
    if (h.sites) |s| return s;
    if (h.sites_refused) return null;
    for (heap_sizes) |size| {
        const head = std.mem.alignForward(usize, @sizeOf(Sites), 64);
        const block = usys.lifeBlock(head + size) orelse continue;
        const s: *Sites = @ptrCast(@alignCast(block.ptr));
        s.* = .{ .heap = heapalloc.Allocator.init(block[head..]), .log = h.log, .jar = undefined, .policy = h.cookie_policy };
        s.heaps[0] = &s.heap;
        s.jar = .{ .a = s.heap.allocator() };
        if (h.store_view != 0) {
            s.view = h.store_view;
            s.buf = h.store_buf;
            s.dir_len = h.store_dir_len;
            @memcpy(s.dir[0..s.dir_len], h.store_dir[0..s.dir_len]);
        }
        webhost.logf(h.log, "webhost: site data: {d} MB of memory for storage and cookies, more as sites need it (to {d} MB){s}", .{ size >> 20, max_heaps * heap_sizes[0] >> 20, if (s.view == 0) ", kept in memory only" else "" });
        h.sites = s;
        return s;
    }
    h.sites_refused = true;
    webhost.warnf(h.log, "webhost: site data: no memory for storage or cookies; pages have none", .{});
    return null;
}

fn now() u64 {
    return usys.nowMs();
}

/// Wall-clock milliseconds for cookie expiry (a machine with no clock
/// yet counts from the source's date: expiry is then only approximate).
pub fn wallMs() i64 {
    if (usys.wallMs()) |w| return @intCast(w);
    return 1797595200 * 1000 + @as(i64, @intCast(usys.nowMs()));
}

// ---------------------------------------------------------- the disk

fn pathOf(s: *Sites, name: []const u8, ext: []const u8, out: []u8) ?[]const u8 {
    const hash = std.hash.Wyhash.hash(0, name);
    return std.fmt.bufPrint(out, "{s}/{x:0>16}.{s}", .{ s.dirText(), hash, ext }) catch null;
}

fn makeDir(s: *Sites) void {
    if (s.dir_made) return;
    _ = fsc.fsMkdir(s.view, s.buf, s.dirText());
    s.dir_made = true;
}

/// The folder's files counted once, for the disk bound.
fn knowDisk(s: *Sites) void {
    if (s.disk_known or s.view == 0) return;
    s.disk_known = true;
    const n = fsc.fsList(s.view, s.buf, s.dirText()) orelse return;
    var names: [8192]u8 = undefined;
    const ln = @min(n, names.len);
    @memcpy(names[0..ln], s.buf[0..ln]);
    var it = std.mem.splitScalar(u8, names[0..ln], '\n');
    while (it.next()) |nm| {
        if (nm.len == 0) continue;
        var p: [256]u8 = undefined;
        const full = std.fmt.bufPrint(&p, "{s}/{s}", .{ s.dirText(), nm }) catch continue;
        const st = fsc.fsStat(s.view, s.buf, full) orelse continue;
        s.disk_total += st.size;
    }
}

/// Writes in pieces the view's buffer holds.
const FileOut = struct {
    s: *Sites,
    fd: u64,
    off: u64,
    ok: bool = true,

    fn put(w: *FileOut, bytes: []const u8) void {
        var at: usize = 0;
        while (w.ok and at < bytes.len) {
            const n = @min(bytes.len - at, shared.fs_max_io);
            if (!fsc.fsWriteAt(w.s.view, w.s.buf, w.fd, w.off, bytes[at .. at + n])) w.ok = false;
            w.off += n;
            at += n;
        }
    }
};

fn openFile(s: *Sites, path: []const u8) ?u64 {
    return switch (fsc.fsOpen(s.view, s.buf, path, 1)) {
        .fd => |fd| fd,
        .err => |e| {
            webhost.warnf(s.log, "webhost: storage: cannot open {s}: {s}", .{ path, @tagName(e) });
            return null;
        },
    };
}

/// An origin's file brought up to date: its pending records appended,
/// or a snapshot written and renamed over it.
fn flushOrigin(s: *Sites, o: *Origin) void {
    if (o.dirty_ms == 0) return;
    o.dirty_ms = 0;
    if (s.view == 0) {
        o.pending.clearRetainingCapacity();
        return;
    }
    makeDir(s);
    knowDisk(s);
    var pb: [256]u8 = undefined;
    const path = pathOf(s, o.name, "dat", &pb) orelse return;
    const snap_len = sitestore.snapshotLen(&o.store, o.name);
    const appended = o.file_len + o.pending.items.len;
    if (!o.snapshot and o.on_disk and o.file_len > 0 and appended <= 2 * snap_len + compact_slack) {
        const fd = openFile(s, path) orelse return;
        defer fsc.fsClose(s.view, fd);
        var w: FileOut = .{ .s = s, .fd = fd, .off = o.file_len };
        w.put(o.pending.items);
        if (!w.ok) {
            webhost.warnf(s.log, "webhost: storage: writing {s} failed; its file is rewritten next", .{path});
            o.snapshot = true;
            o.dirty_ms = now();
            return;
        }
        s.disk_total = s.disk_total + o.pending.items.len;
        o.file_len = w.off;
        o.pending.clearRetainingCapacity();
        return;
    }
    // A snapshot: the new file whole, then renamed over the old.
    var nb: [256]u8 = undefined;
    const tmp = pathOf(s, o.name, "new", &nb) orelse return;
    const first = !o.on_disk;
    {
        _ = fsc.fsDelete(s.view, s.buf, tmp);
        const fd = openFile(s, tmp) orelse return;
        defer fsc.fsClose(s.view, fd);
        var w: FileOut = .{ .s = s, .fd = fd, .off = 0 };
        var hb: [8 + 2 + 512]u8 = undefined;
        w.put(hb[0..sitestore.writeHeader(&hb, o.name)]);
        for (o.store.items.items) |it| {
            var kl: [4]u8 = undefined;
            std.mem.writeInt(u32, &kl, @intCast(it.key.len), .little);
            const head = sitestore.recordHead(.set, &.{ &kl, it.key, it.value });
            w.put(&head);
            w.put(&kl);
            w.put(it.key);
            w.put(it.value);
        }
        if (!w.ok) {
            webhost.warnf(s.log, "webhost: storage: writing {s} failed", .{tmp});
            o.dirty_ms = now();
            return;
        }
    }
    if (!fsc.fsRename(s.view, s.buf, tmp, path)) {
        webhost.warnf(s.log, "webhost: storage: {s} could not take its new file", .{path});
        o.dirty_ms = now();
        return;
    }
    s.disk_total = s.disk_total -| o.file_len + snap_len;
    o.file_len = snap_len;
    o.on_disk = true;
    o.snapshot = false;
    o.pending.clearRetainingCapacity();
    // Said once a host life, after the first whole write: where the
    // pages' storage went (the browser drill waits for it).
    if (first and !s.said_kept) webhost.logf(s.log, "webhost: storage: kept {s} in {s}", .{ o.name, s.dirText() });
    if (first) s.said_kept = true;
}

/// An origin's file read into a fresh store, a record at a time (a
/// 5 MB value never needs its whole file in memory beside it); a torn
/// tail is cut off.
fn loadOrigin(s: *Sites, o: *Origin) void {
    if (s.view == 0) return;
    var pb: [256]u8 = undefined;
    const path = pathOf(s, o.name, "dat", &pb) orelse return;
    const st = fsc.fsStat(s.view, s.buf, path) orelse return;
    if (st.size == 0) return;
    const fd = switch (fsc.fsOpen(s.view, s.buf, path, 0)) {
        .fd => |f| f,
        .err => return,
    };
    defer fsc.fsClose(s.view, fd);
    const al = s.oa(o);
    var head: [8 + 2 + 512]u8 = undefined;
    const hl = sitestore.headerLen(o.name);
    if (hl > head.len or readAt(s, fd, 0, head[0..hl]) != hl) return;
    var want: [8 + 2 + 512]u8 = undefined;
    _ = sitestore.writeHeader(&want, o.name);
    if (!std.mem.eql(u8, head[0..hl], want[0..hl])) {
        webhost.warnf(s.log, "webhost: storage: {s} is not {s}'s; left as it is", .{ path, o.name });
        return;
    }
    var at: u64 = hl;
    var n: usize = 0;
    while (at + 9 <= st.size) {
        var rh: [9]u8 = undefined;
        if (readAt(s, fd, at, &rh) != 9) break;
        const l = std.mem.readInt(u32, rh[0..4], .little);
        if (l == 0 or l > st.size - at - 8) break;
        const body = al.alloc(u8, l) catch {
            webhost.warnf(s.log, "webhost: storage: no memory to read {s}'s record of {d} KB", .{ o.name, l / 1024 });
            break;
        };
        defer al.free(body);
        if (readAt(s, fd, at + 8, body) != l) break;
        if (std.hash.Crc32.hash(body) != std.mem.readInt(u32, rh[4..8], .little)) break;
        const rop = std.enums.fromInt(sitestore.Op, body[0]) orelse break;
        o.store.apply(al, rop, body[1..]) catch break;
        at += 8 + l;
        n += 1;
    }
    if (at < st.size) {
        _ = fsc.fsTruncate(s.view, fd, at);
        webhost.warnf(s.log, "webhost: storage: {s}: a torn write of {d} bytes cut off; {d} records kept", .{ o.name, st.size - at, n });
    }
    o.on_disk = true;
    o.file_len = at;
    webhost.logf(s.log, "webhost: storage: loaded {s} ({d} bytes, {d} keys)", .{ o.name, o.store.used, o.store.len() });
}

fn readAt(s: *Sites, fd: u64, off: u64, out: []u8) usize {
    var got: usize = 0;
    while (got < out.len) {
        const n = fsc.fsReadAt(s.view, fd, off + got, @min(shared.fs_max_io, out.len - got)) orelse break;
        if (n == 0) break;
        @memcpy(out[got .. got + n], s.buf[0..n]);
        got += n;
    }
    return got;
}

/// The heap for an origin about to be loaded: the one with the most
/// room, another mapped when none has an origin's quota free.
fn pickHeap(s: *Sites) u8 {
    var best: u8 = 0;
    var room: usize = 0;
    var mapped: usize = 0;
    for (s.heaps, 0..) |hp, i| if (hp) |x| {
        mapped += 1;
        const r = (x.region.len / 4 * 3) -| x.live;
        if (r > room) {
            room = r;
            best = @intCast(i);
        }
    };
    if (room >= sitestore.quota + compact_slack or mapped == max_heaps or s.heap_refused) return best;
    for (heap_sizes) |size| {
        const block = usys.lifeBlock(size) orelse continue;
        const head = std.mem.alignForward(usize, @sizeOf(heapalloc.Allocator), 64);
        const x: *heapalloc.Allocator = @ptrCast(@alignCast(block.ptr));
        x.* = heapalloc.Allocator.init(block[head..]);
        s.heaps[mapped] = x;
        webhost.logf(s.log, "webhost: site data: another {d} MB heap for storage ({d} of {d})", .{ size >> 20, mapped + 1, max_heaps });
        return @intCast(mapped);
    }
    s.heap_refused = true;
    webhost.warnf(s.log, "webhost: site data: no room for another heap; origins share what there is", .{});
    return best;
}

fn dropOrigin(s: *Sites, i: usize) void {
    const o = s.origins.orderedRemove(i);
    flushOrigin(s, o);
    o.store.deinit(s.oa(o));
    o.pending.deinit(s.oa(o));
    s.a().free(o.name);
    s.a().destroy(o);
}

/// Room in memory: the least recently used origins of heap `hp` (not
/// `keep`) go, written first, until the heap is under three quarters
/// with `need` bytes more; and any, past `max_loaded` origins.
fn makeRoom(s: *Sites, hp: u8, keep: ?*Origin, need: usize) void {
    const x = s.heaps[hp].?;
    const high = x.region.len / 4 * 3;
    while (x.live + need > high or s.origins.items.len >= max_loaded) {
        const by_heap = x.live + need > high;
        var worst: ?usize = null;
        for (s.origins.items, 0..) |o, i| {
            if (o == keep or (by_heap and o.hp != hp)) continue;
            if (worst == null or o.last_use < s.origins.items[worst.?].last_use) worst = i;
        }
        const i = worst orelse return;
        webhost.logf(s.log, "webhost: storage: {s} dropped from memory ({d} KB; kept on disk)", .{ s.origins.items[i].name, s.origins.items[i].store.used / 1024 });
        dropOrigin(s, i);
    }
}

fn originFor(s: *Sites, name: []const u8) ?*Origin {
    for (s.origins.items) |o| if (std.mem.eql(u8, o.name, name)) {
        o.last_use = now();
        return o;
    };
    const hp = pickHeap(s);
    makeRoom(s, hp, null, 0);
    const o = s.a().create(Origin) catch return null;
    o.* = .{ .name = s.a().dupe(u8, name) catch {
        s.a().destroy(o);
        return null;
    }, .hp = hp, .last_use = now() };
    s.origins.append(s.a(), o) catch {
        s.a().free(o.name);
        s.a().destroy(o);
        return null;
    };
    loadOrigin(s, o);
    return o;
}

fn sessionFor(s: *Sites, page: u8, badge: u64, name: []const u8) ?*Session {
    for (s.sessions.items) |x| if (x.page == page and x.badge == badge and std.mem.eql(u8, x.name, name)) return x;
    const x = s.a().create(Session) catch return null;
    x.* = .{ .page = page, .badge = badge, .name = s.a().dupe(u8, name) catch {
        s.a().destroy(x);
        return null;
    } };
    s.sessions.append(s.a(), x) catch {
        s.a().free(x.name);
        s.a().destroy(x);
        return null;
    };
    return x;
}

/// Append a record to an origin's pending ones (or, when they would
/// outgrow what a snapshot is, give them up for a snapshot).
fn logOp(s: *Sites, o: *Origin, rec: sitestore.Op, key: []const u8, value: []const u8) void {
    if (o.dirty_ms == 0) o.dirty_ms = now();
    if (s.view == 0 or o.snapshot) return;
    var kl: [4]u8 = undefined;
    std.mem.writeInt(u32, &kl, @intCast(key.len), .little);
    const parts: []const []const u8 = switch (rec) {
        .set => &.{ &kl, key, value },
        .remove => &.{key},
        .clear => &.{},
    };
    var n: usize = 0;
    for (parts) |p| n += p.len;
    const total = 9 + n;
    if (o.pending.items.len + total > o.store.used + compact_slack or (!o.on_disk and o.pending.items.len == 0)) {
        // A first file, or records past the data's own size: a snapshot.
        o.snapshot = true;
        o.pending.clearAndFree(s.oa(o));
        return;
    }
    o.pending.ensureUnusedCapacity(s.oa(o), total) catch {
        o.snapshot = true;
        o.pending.clearAndFree(s.oa(o));
        return;
    };
    const head = sitestore.recordHead(rec, parts);
    o.pending.appendSliceAssumeCapacity(&head);
    for (parts) |p| o.pending.appendSliceAssumeCapacity(p);
}

/// Every origin changed more than a second ago written (or all of them,
/// `all`); the jar too when it is due. Takes the lock.
pub fn flush(s: *Sites, all: bool) void {
    s.lock.acquire();
    defer s.lock.release();
    const t = now();
    for (s.origins.items) |o| if (o.dirty_ms != 0 and (all or t -| o.dirty_ms >= flush_after_ms)) flushOrigin(s, o);
    if (s.jar_dirty_ms != 0 and (all or t -| s.jar_dirty_ms >= jar_after_ms)) saveJar(s);
}

/// Whether anything waits to be written.
pub fn dirty(s: *Sites) bool {
    for (s.origins.items) |o| if (o.dirty_ms != 0) return true;
    return s.jar_dirty_ms != 0;
}

// ------------------------------------------------- the page's requests

pub const Out = union(enum) { ok, none, count: u64, text: usize, refused: wire.RefuseCode };

/// What changed, for the `storage` events of the origin's other pages:
/// the old value is the heap's, handed to `notify` (which frees it).
pub const Change = struct { key: ?[]const u8, old: ?[]u8, new: ?[]const u8, alloc: std.mem.Allocator };

pub const Asker = struct {
    page: u8,
    badge: u64,
    /// The document's origin and URL as the host recorded them (never
    /// the page's word); null: an opaque origin, refused.
    origin: ?[]const u8,
    url: []const u8,
    /// The top-level document's URL when the asker is a frame (empty:
    /// the asker is the top-level document, or a frame whose chain left
    /// the top's site): `document.cookie` in a frame of another site is
    /// a third-party context.
    top: []const u8 = "",
    page_is_frame: bool = false,
};

/// One storage operation. `key` and `value` are the page's (copied out
/// of its buffer by the caller), `arg` the index or offset; the answer's
/// text is written to `out`. `change` is set by a write of the origin's
/// `localStorage` (the caller sends the events and calls `notify`).
pub fn op(s: *Sites, who: Asker, raw_op: u64, arg: u64, key: []const u8, value: []const u8, out: []u8, change: *?Change) Out {
    s.lock.acquire();
    defer s.lock.release();
    const session = raw_op & wire.storage_session != 0;
    const o_op = std.enums.fromInt(wire.StorageOp, raw_op & 0xff) orelse return .{ .refused = .bad_url };
    const stage = &s.stage[who.page];
    if (o_op != .set_more and o_op != .set) stage.clearRetainingCapacity();
    switch (o_op) {
        .cookie_get, .cookie_set, .cookie_enabled => return cookieOp(s, who, o_op, value, out),
        else => {},
    }
    const name = who.origin orelse return .{ .refused = .policy };
    var o: ?*Origin = null;
    var store: *sitestore.Store = undefined;
    if (session) {
        const x = sessionFor(s, who.page, who.badge, name) orelse return .{ .refused = .memory };
        store = &x.store;
    } else {
        o = originFor(s, name) orelse return .{ .refused = .memory };
        store = &o.?.store;
    }
    // Where the store's items live: an origin's heap, or the first.
    const sa = if (o) |x| s.oa(x) else s.a();
    switch (o_op) {
        .get, .get_from => {
            const v = store.get(key) orelse return .none;
            if (o_op == .get and v.len > out.len) return .{ .count = v.len };
            const from: usize = if (o_op == .get) 0 else @intCast(@min(arg, v.len));
            const n = @min(v.len - from, out.len);
            @memcpy(out[0..n], v[from .. from + n]);
            return .{ .text = n };
        },
        .set_more => {
            if (stage.items.len + value.len > sitestore.quota) {
                stage.clearRetainingCapacity();
                return .{ .refused = .quota };
            }
            stage.appendSlice(s.a(), value) catch {
                stage.clearAndFree(s.a());
                return .{ .refused = .quota };
            };
            return .ok;
        },
        .set => {
            var whole = value;
            if (stage.items.len > 0) {
                stage.appendSlice(s.a(), value) catch {
                    stage.clearAndFree(s.a());
                    return .{ .refused = .quota };
                };
                whole = stage.items;
            }
            defer if (stage.items.len > 0) stage.clearAndFree(s.a());
            if (!store.fits(key, whole)) return .{ .refused = .quota };
            if (o) |or_| {
                // The folder's bound: a write that grows the data.
                const old: usize = if (store.get(key)) |ov| key.len + ov.len else 0;
                const grow = (key.len + whole.len) -| old;
                knowDisk(s);
                if (s.view != 0 and grow > 0 and s.disk_total + grow > disk_limit) {
                    if (!s.said_full) webhost.warnf(s.log, "webhost: storage: the folder is at its {d} MB; {s}'s write refused (nothing of another site is deleted)", .{ disk_limit >> 20, name });
                    s.said_full = true;
                    return .{ .refused = .quota };
                }
                makeRoom(s, or_.hp, or_, key.len + whole.len);
            }
            const old = store.set(sa, key, whole) catch return .{ .refused = .quota };
            if (o) |or_| {
                logOp(s, or_, .set, key, whole);
                change.* = .{ .key = key, .old = old, .new = store.get(key), .alloc = sa };
            } else if (old) |x| sa.free(x);
            return .ok;
        },
        .remove => {
            const old = store.remove(sa, key) orelse return .ok;
            if (o) |or_| {
                logOp(s, or_, .remove, key, "");
                change.* = .{ .key = key, .old = old, .new = null, .alloc = sa };
            } else sa.free(old);
            return .ok;
        },
        .clear => {
            if (store.len() == 0) return .ok;
            store.clear(sa);
            if (o) |or_| {
                logOp(s, or_, .clear, "", "");
                change.* = .{ .key = null, .old = null, .new = null, .alloc = sa };
            }
            return .ok;
        },
        .key_at => {
            const k = store.keyAt(@intCast(@min(arg, std.math.maxInt(u32)))) orelse return .none;
            const n = @min(k.len, out.len);
            @memcpy(out[0..n], k[0..n]);
            return .{ .text = n };
        },
        .length => return .{ .count = store.len() },
        .usage => return .{ .count = store.used },
        else => return .{ .refused = .bad_url },
    }
}

/// The events for a change: one for each page in `to` (the origin's
/// other pages, as the host found them), then the old value freed.
/// Holding the host's lock.
pub fn notify(s: *Sites, to: []const u8, url: []const u8, c: Change) void {
    s.lock.acquire();
    defer s.lock.release();
    defer if (c.old) |x| c.alloc.free(x);
    for (to) |pg| {
        var n: usize = 0;
        for (s.events.items) |e| if (e.page == pg) {
            n += 1;
        };
        if (n >= max_events) {
            for (s.events.items, 0..) |e, i| if (e.page == pg) {
                freeEvent(s, s.events.orderedRemove(i));
                break;
            };
            webhost.warnf(s.log, "webhost: page {d}: storage events past {d} unread; the oldest dropped", .{ pg, max_events });
        }
        const e: Event = .{
            .page = pg,
            .url = s.a().dupe(u8, url) catch return,
            .key = if (c.key) |k| s.a().dupe(u8, k) catch null else null,
            .old = if (c.old) |v| s.a().dupe(u8, v) catch null else null,
            .new = if (c.new) |v| s.a().dupe(u8, v) catch null else null,
        };
        s.events.append(s.a(), e) catch freeEvent(s, e);
    }
}

fn freeEvent(s: *Sites, e: Event) void {
    s.a().free(e.url);
    if (e.key) |x| s.a().free(x);
    if (e.old) |x| s.a().free(x);
    if (e.new) |x| s.a().free(x);
}

/// Page `pg`'s next storage event into `d` (the URL, key, old and new
/// value, each cut to what is left of the buffer), as the command's
/// fields; null when it has none.
pub fn takeEvent(s: *Sites, pg: u8, d: []u8) ?wire.HostResp {
    s.lock.acquire();
    defer s.lock.release();
    for (s.events.items, 0..) |e, i| {
        if (e.page != pg) continue;
        const ev = s.events.orderedRemove(i);
        defer freeEvent(s, ev);
        var at: usize = 0;
        var lens: [4]u64 = undefined;
        for ([_]?[]const u8{ ev.url, ev.key, ev.old, ev.new }, 0..) |t, j| {
            const x = t orelse "";
            const n = @min(x.len, d.len - at);
            @memcpy(d[at .. at + n], x[0..n]);
            at += n;
            lens[j] = n;
        }
        const flags: u64 = @as(u64, @intFromBool(ev.key == null)) | (@as(u64, @intFromBool(ev.old == null)) << 1) | (@as(u64, @intFromBool(ev.new == null)) << 2);
        return .{ .storage_event = .{ .urlkey = lens[0] | (lens[1] << 32), .values = lens[2] | (lens[3] << 32), .flags = flags } };
    }
    return null;
}

pub fn hasEvent(s: *Sites, pg: u8) bool {
    s.lock.acquire();
    defer s.lock.release();
    for (s.events.items) |e| if (e.page == pg) return true;
    return false;
}

/// A page goes: its sessionStorage (a tab's own: kept by `badge`, so a
/// page domain made again for the same tab in its slot does not inherit
/// it — a tab whose page crashed starts over), its events, its stage.
pub fn pageGone(s: *Sites, pg: u8, badge: u64, keep_session: bool) void {
    s.lock.acquire();
    defer s.lock.release();
    s.stage[pg].clearAndFree(s.a());
    var i: usize = 0;
    while (i < s.events.items.len) {
        if (s.events.items[i].page == pg) freeEvent(s, s.events.orderedRemove(i)) else i += 1;
    }
    if (keep_session) return;
    i = 0;
    while (i < s.sessions.items.len) {
        const x = s.sessions.items[i];
        if (x.page == pg and x.badge == badge) {
            _ = s.sessions.orderedRemove(i);
            x.store.deinit(s.a());
            s.a().free(x.name);
            s.a().destroy(x);
        } else i += 1;
    }
}

// --------------------------------------------------------- the jar

fn jarPath(s: *Sites) ?[]const u8 {
    return if (s.view == 0) null else "cookies.dat";
}

fn loadJar(s: *Sites) void {
    if (s.jar_loaded) return;
    s.jar_loaded = true;
    if (s.view == 0) return;
    const st = fsc.fsStat(s.view, s.buf, "cookies.dat") orelse return;
    if (st.size == 0 or st.size > cookies.max_bytes * 2) return;
    const bytes = s.a().alloc(u8, @intCast(st.size)) catch return;
    defer s.a().free(bytes);
    const got = fsc.readWhole(s.view, s.buf, "cookies.dat", bytes) orelse return;
    const n = s.jar.read(got, wallMs());
    webhost.logf(s.log, "webhost: cookies: {d} kept from the last session; third-party cookies: {s}", .{ n, s.policy.word() });
}

fn saveJar(s: *Sites) void {
    s.jar_dirty_ms = 0;
    if (jarPath(s) == null or !s.jar.dirty) return;
    s.jar.sweep(@divFloor(wallMs(), 1000));
    const len = s.jar.fileLen();
    const bytes = s.a().alloc(u8, len) catch {
        s.jar_dirty_ms = now();
        return;
    };
    defer s.a().free(bytes);
    _ = s.jar.write(bytes);
    _ = fsc.fsDelete(s.view, s.buf, "cookies.new");
    const fd = openFile(s, "cookies.new") orelse return;
    var w: FileOut = .{ .s = s, .fd = fd, .off = 0 };
    w.put(bytes);
    fsc.fsClose(s.view, fd);
    if (!w.ok or !fsc.fsRename(s.view, s.buf, "cookies.new", "cookies.dat")) {
        webhost.warnf(s.log, "webhost: cookies: writing cookies.dat failed", .{});
        s.jar_dirty_ms = now();
        return;
    }
    s.jar.dirty = false;
}

fn jarChanged(s: *Sites) void {
    if (s.jar.dirty and s.jar_dirty_ms == 0) s.jar_dirty_ms = now();
}

/// `document.cookie` and `navigator.cookieEnabled`, for the document
/// the host served the page (a top-level document: same-site with
/// itself).
fn cookieOp(s: *Sites, who: Asker, o: wire.StorageOp, value: []const u8, out: []u8) Out {
    if (o == .cookie_enabled) return .{ .count = @intFromBool(s.policy != .block_all) };
    // An opaque origin (an error page, a document of no URL) has none.
    if (who.origin == null or who.url.len == 0) return if (o == .cookie_get) .{ .text = 0 } else .ok;
    if (s.policy == .block_all) return if (o == .cookie_get) .{ .text = 0 } else .ok;
    // A frame's document.cookie (RFC 6265bis §5.2's "site for
    // cookies"): same-site with the top only when the host's record of
    // the frame's chain is; otherwise a third-party context, which the
    // default setting blocks — reads empty, writes dropped — as browsers
    // with third-party cookies blocked do.
    var same = true;
    if (who.page_is_frame) {
        same = who.top.len > 0 and cookies.sameSite(who.top, who.url);
        if (!same and s.policy == .block_third) {
            if (o == .cookie_set) webhost.logf(s.log, "webhost: cookies: document.cookie in a frame of {s} not kept (a third-party context)", .{who.origin.?});
            return if (o == .cookie_get) .{ .text = 0 } else .ok;
        }
    }
    loadJar(s);
    const ctx: cookies.Context = .{ .url = who.url, .http = false, .same_site = same };
    if (o == .cookie_get) return .{ .text = s.jar.header(ctx, wallMs(), out).len };
    const r = s.jar.store(value, ctx, wallMs());
    jarChanged(s);
    if (r == .refused) webhost.logf(s.log, "webhost: cookies: document.cookie on {s} refused: {s}", .{ who.origin.?, @tagName(r.refused) });
    return .ok;
}

/// What a request carries and keeps, decided by the host for each hop.
pub const RequestCtx = struct {
    /// The URL of the hop.
    url: []const u8,
    /// The top-level document's URL (the site for cookies), as the host
    /// recorded it; empty: none (a new tab's first navigation).
    top: []const u8,
    /// A top-level navigation (the page's document itself).
    nav: bool,
    /// The user's own navigation (typed, a bookmark): same-site whatever
    /// the document before it.
    user: bool,
    /// The redirect chain so far stayed same-site (a navigation's).
    chain_same: bool = true,
    post: bool,
    /// Credentials mode for a script's request; `include` for the rest.
    creds: u64 = wire.creds_include,
    /// The requester's origin (a script's request, the document's).
    origin: []const u8 = "",
};

fn originOfUrl(url: []const u8) []const u8 {
    return cookies.originText(url);
}

/// The cookies' context for a hop, or null when this hop carries and
/// keeps none (the policy, the credentials mode).
fn jarCtx(s: *Sites, r: RequestCtx) ?cookies.Context {
    if (s.policy == .block_all) return null;
    if (r.creds == wire.creds_omit) return null;
    if (r.creds == wire.creds_same_origin and r.origin.len > 0 and !std.ascii.eqlIgnoreCase(originOfUrl(r.url), r.origin)) return null;
    var same: bool = undefined;
    if (r.nav) {
        // A navigation's site for cookies is its own URL; whether it is
        // same-site is the initiator's (the document before it) unless
        // the user asked for it.
        same = r.chain_same and (r.user or r.top.len == 0 or cookies.sameSite(r.top, r.url));
    } else {
        same = r.top.len > 0 and cookies.sameSite(r.top, r.url);
        // Third-party: a cross-site subresource or script request.
        if (!same and s.policy == .block_third) return null;
    }
    return .{ .url = r.url, .http = true, .same_site = same, .top_level = r.nav, .safe_method = !r.post };
}

/// The `Cookie` header's value for a hop into `out` (empty: none).
pub fn cookieHeader(s: *Sites, r: RequestCtx, out: []u8) []const u8 {
    s.lock.acquire();
    defer s.lock.release();
    const ctx = jarCtx(s, r) orelse return out[0..0];
    loadJar(s);
    return s.jar.header(ctx, wallMs(), out);
}

/// A response's `Set-Cookie` lines for a hop.
pub fn takeSetCookies(s: *Sites, r: RequestCtx, lines: []const []const u8) void {
    if (lines.len == 0) return;
    s.lock.acquire();
    defer s.lock.release();
    const ctx = jarCtx(s, r) orelse {
        var hb: [256]u8 = undefined;
        const t = cookies.target(r.url, &hb);
        webhost.logf(s.log, "webhost: cookies: {d} from {s} not kept ({s})", .{ lines.len, if (t) |x| x.host else "?", if (s.policy == .block_all) "cookies are blocked" else if (r.creds != wire.creds_include) "the request's credentials mode" else "a third-party context" });
        return;
    };
    loadJar(s);
    for (lines) |l| {
        const res = s.jar.store(l, ctx, wallMs());
        if (res == .refused) {
            const eq = std.mem.indexOfScalar(u8, l, '=') orelse l.len;
            webhost.logf(s.log, "webhost: cookies: {s} from {s} refused: {s}", .{ l[0..@min(eq, 40)], originOfUrl(r.url), @tagName(res.refused) });
        }
    }
    jarChanged(s);
}

pub fn setPolicy(s: *Sites, p: CookiePolicy) void {
    s.lock.acquire();
    defer s.lock.release();
    s.policy = p;
}

pub fn cookieCount(s: *Sites, host: []const u8) usize {
    s.lock.acquire();
    defer s.lock.release();
    loadJar(s);
    return s.jar.countFor(host);
}

/// The browser closes: what waits is written, session cookies go.
pub fn close(s: *Sites) void {
    flush(s, true);
    s.lock.acquire();
    defer s.lock.release();
    s.jar.endSession();
}

// ------------------------------------------------ Settings' questions

pub const SiteRow = struct { site: [128]u8 = undefined, site_len: usize = 0, storage: u64 = 0, cookies: u64 = 0 };

fn rowFor(rows: []SiteRow, n: *usize, host: []const u8) ?*SiteRow {
    const st = cookies.site(host);
    for (rows[0..n.*]) |*r| if (std.ascii.eqlIgnoreCase(r.site[0..r.site_len], st)) return r;
    if (n.* == rows.len or st.len > 128) return null;
    const r = &rows[n.*];
    r.* = .{};
    r.site_len = st.len;
    for (st, r.site[0..st.len]) |ch, *o| o.* = std.ascii.toLower(ch);
    n.* += 1;
    return r;
}

fn hostOfOrigin(origin: []const u8, buf: []u8) []const u8 {
    const t = cookies.target(origin, buf) orelse return "";
    return t.host;
}

/// Every site with storage or cookies, grouped by registrable domain:
/// the origins on disk (from their files' headers) and in memory, the
/// cookies by their domains. How many rows.
pub fn listSites(s: *Sites, rows: []SiteRow) usize {
    s.lock.acquire();
    defer s.lock.release();
    var n: usize = 0;
    var hb: [600]u8 = undefined;
    for (s.origins.items) |o| {
        if (o.on_disk) continue;
        const r = rowFor(rows, &n, hostOfOrigin(o.name, &hb)) orelse continue;
        r.storage += o.store.used;
    }
    if (s.view != 0) {
        if (fsc.fsList(s.view, s.buf, s.dirText())) |ln| {
            var names: [8192]u8 = undefined;
            const l = @min(ln, names.len);
            @memcpy(names[0..l], s.buf[0..l]);
            var it = std.mem.splitScalar(u8, names[0..l], '\n');
            while (it.next()) |nm| {
                if (!std.mem.endsWith(u8, nm, ".dat")) continue;
                var p: [256]u8 = undefined;
                const full = std.fmt.bufPrint(&p, "{s}/{s}", .{ s.dirText(), nm }) catch continue;
                var head: [8 + 2 + 512]u8 = undefined;
                const origin = readOriginOf(s, full, &head) orelse continue;
                const st = fsc.fsStat(s.view, s.buf, full) orelse continue;
                const r = rowFor(rows, &n, hostOfOrigin(origin, &hb)) orelse continue;
                r.storage += st.size;
            }
        }
    }
    loadJar(s);
    for (s.jar.list.items) |c| {
        const r = rowFor(rows, &n, c.domain) orelse continue;
        r.cookies += 1;
    }
    return n;
}

fn readOriginOf(s: *Sites, path: []const u8, head: []u8) ?[]const u8 {
    const fd = switch (fsc.fsOpen(s.view, s.buf, path, 0)) {
        .fd => |f| f,
        .err => return null,
    };
    defer fsc.fsClose(s.view, fd);
    const got = fsc.fsReadAt(s.view, fd, 0, head.len) orelse return null;
    @memcpy(head[0..got], s.buf[0..got]);
    if (got < sitestore.magic.len + 2 or !std.mem.eql(u8, head[0..sitestore.magic.len], sitestore.magic)) return null;
    const ol = std.mem.readInt(u16, head[sitestore.magic.len..][0..2], .little);
    if (sitestore.magic.len + 2 + ol > got) return null;
    return head[sitestore.magic.len + 2 .. sitestore.magic.len + 2 + ol];
}

pub const Cleared = struct { files: usize = 0, cookies: usize = 0 };

/// A site's data (registrable domain of `site_host`; empty: every
/// site's) cleared: `storage` its `localStorage` from memory and disk,
/// `jar` its cookies. Pages keep their sessionStorage.
pub fn clearSite(s: *Sites, site_host: []const u8, storage: bool, jar: bool) Cleared {
    s.lock.acquire();
    defer s.lock.release();
    var out: Cleared = .{};
    const want = cookies.site(site_host);
    var hb: [600]u8 = undefined;
    if (storage) {
        var i: usize = 0;
        while (i < s.origins.items.len) {
            const o = s.origins.items[i];
            if (site_host.len == 0 or std.ascii.eqlIgnoreCase(cookies.site(hostOfOrigin(o.name, &hb)), want)) {
                o.dirty_ms = 0; // nothing of it is written again
                _ = s.origins.orderedRemove(i);
                o.store.deinit(s.oa(o));
                o.pending.deinit(s.oa(o));
                s.a().free(o.name);
                s.a().destroy(o);
            } else i += 1;
        }
        if (s.view != 0) if (fsc.fsList(s.view, s.buf, s.dirText())) |ln| {
            var names: [8192]u8 = undefined;
            const l = @min(ln, names.len);
            @memcpy(names[0..l], s.buf[0..l]);
            var it = std.mem.splitScalar(u8, names[0..l], '\n');
            while (it.next()) |nm| {
                if (nm.len == 0) continue;
                var p: [256]u8 = undefined;
                const full = std.fmt.bufPrint(&p, "{s}/{s}", .{ s.dirText(), nm }) catch continue;
                if (site_host.len > 0) {
                    var head: [8 + 2 + 512]u8 = undefined;
                    const origin = readOriginOf(s, full, &head) orelse continue;
                    if (!std.ascii.eqlIgnoreCase(cookies.site(hostOfOrigin(origin, &hb)), want)) continue;
                }
                const size: u64 = if (fsc.fsStat(s.view, s.buf, full)) |st| st.size else 0;
                if (fsc.fsDelete(s.view, s.buf, full) == .ok) {
                    out.files += 1;
                    s.disk_total -|= size;
                }
            }
        };
        s.said_full = false;
    }
    if (jar) {
        loadJar(s);
        out.cookies = s.jar.clearSite(site_host);
        if (out.cookies > 0) {
            s.jar.dirty = true;
            saveJar(s);
        }
    }
    return out;
}
