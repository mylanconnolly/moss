//! The top bar's notices: the bell with its count, the banners, and the
//! list under the bell. The bar process is the notice service's one
//! display client: it holds the control end (`noticectl`, introduced by
//! name like every end of the service) and draws notices as data, never
//! a sender's widgets. lib/noticeview.zig decides which banners show and
//! for how long; this file asks the service, draws, and answers clicks.
//!
//! Banners are surfaces of their own in the compositor's top layer
//! (`top_layer`, granted through the seat's control endpoint, which the
//! bar holds): above every window, never focused, so a banner never
//! takes a keystroke from the window being typed into, and a click
//! beside one still lands on the window under it. The list is a popup
//! like the bar's menus: it takes the focus while it is open, so Escape
//! and a click elsewhere close it.
//!
//! The service is asked on the bar's 100 ms tick, one call that answers
//! from the change count alone (`changes` with no wait), so a banner is
//! up within a tick of the send. When the count moves the rows are read.
//!
//! Which notice may show as a banner is not decided here: the service
//! stamps each row (`banner`), from the urgency, do not disturb and the
//! muted sources, and lib/noticeview.zig obeys the stamp. Do not
//! disturb is the service's preference too; the bar reads it with the
//! change count, draws the bell struck through while it is on, and has
//! a switch for it in the list's header, which asks the service.
//!
//! What it logs (`topbar:` lines the drills read): the bell's place and
//! its count when it changes; each banner's place and its controls';
//! the list's; and what was pressed.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const ui = mosslib.ui;
const nv = mosslib.noticeview;
const wf = @import("windowframe.zig");
const nc = @import("noticecmds.zig");
const localecmds = @import("localecmds.zig");
const apps = @import("appsclient.zig");

const R_UI = wf.R_UI;
const R_TITLE = wf.R_TITLE;

var log_h: u64 = 0;
var control: u64 = 0; // the seat's control endpoint: the top layer is asked there

fn logf(comptime fmt: []const u8, args: anytype) void {
    var b: [200]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&b, fmt, args) catch "topbar: (line too long)");
}

// ------------------------------------------------------------ the list

fn Str(comptime n: usize) type {
    return struct {
        buf: [n]u8 = undefined,
        len: u16 = 0,
        const Self = @This();
        fn get(s: *const Self) []const u8 {
            return s.buf[0..s.len];
        }
        fn set(s: *Self, v: []const u8) void {
            const k = @min(v.len, n);
            @memcpy(s.buf[0..k], v[0..k]);
            s.len = @intCast(k);
        }
    };
}

const Button = struct { id: Str(24) = .{}, label: Str(24) = .{} };
const Entry = struct {
    id: u64 = 0,
    title: Str(80) = .{},
    body: Str(400) = .{},
    icon: Str(32) = .{},
    origin: Str(24) = .{},
    /// Of origin `system`: a unit of the machine (or the session's own
    /// service), named by what it is (`noticeview.systemOrigin`), never
    /// looked up among the session's applications.
    system: bool = false,
    /// Of origin `node`: the node another machine's notice came from (as
    /// this machine's hub stamped it), and the name drawn for it ("Network
    /// on node 2", `noticeview.originLabel`).
    node: u64 = 0,
    label: Str(64) = .{},
    urgency: u8 = 1,
    progress: ?u16 = null,
    buttons: [3]Button = @splat(.{}),
    nbuttons: u8 = 0,
    at: u64 = 0,
    read: bool = false,
    /// The service's stamp: may it show as a banner.
    banner: bool = false,
    /// A notice set for a later time that came due late: "was due 7:00
    /// AM", drawn where how long ago would be (`noticeview.dueText`).
    late: Str(40) = .{},
};
const max_entries = 200;

/// The bar's notice memory: the rows as last read, and a scratch arena
/// to read them with. A shared buffer of its own, made when the bar
/// first has a notice service: kept out of the script runner's static
/// memory, which every application built from it would be charged for.
const Mem = struct {
    entries: [max_entries]Entry,
    arena: [1 << 20]u8,
};
var mem: ?*Mem = null;
var nentries: usize = 0;

fn entryOf(id: u64) ?*Entry {
    const m = mem orelse return null;
    for (m.entries[0..nentries]) |*e| if (e.id == id) return e;
    return null;
}

// ------------------------------------------------------------ state

const Mode = enum { off, on, gone };
var mode: Mode = .off;
var serial: u64 = 0;
var live: u64 = 0;
var unread: u64 = 0;
/// Do not disturb, as the service last said.
var quiet = false;
var last_poll: u64 = 0;
var banners: nv.Banners = .{};
var top_refused = false;
var catalog: apps.Catalog = .{};
var catalog_read = false;

/// Begin: the bar has the control end, or it has none (then no bell).
pub fn setup(log: u64, seat_control: u64) void {
    log_h = log;
    control = seat_control;
    if (!nc.controlHeld()) {
        mode = .off;
        logf("topbar: no notice service was given to the bar; no bell", .{});
        return;
    }
    if (mem == null) {
        const pages = (@sizeOf(Mem) + 4095) / 4096;
        const sh = usys.shmCreate(pages);
        if (sh.err != .ok) return fail("no memory for the notices");
        const m = usys.shmMap(sh.data[0]);
        if (m.err != .ok) return fail("no memory for the notices");
        mem = @ptrFromInt(m.data[0]);
    }
    mode = .on;
    serial = 0;
    banners = .{};
}

fn fail(why: []const u8) void {
    if (mode != .gone) logf("topbar: the notice service has gone ({s}); the bell is off", .{why});
    mode = .gone;
    closeBanners();
    closeList();
    live = 0;
    unread = 0;
}

pub fn active() bool {
    return mode != .off;
}

/// Now, as the notice service stamps (lib/notice.zig, "stamps").
fn wallNow() u64 {
    return mosslib.notice.stampNow(usys.wallMs(), usys.nowMs());
}

// ------------------------------------------------------------ the bell

var bell_x: usize = 0;
var bell_w: usize = 0;
var logged_count: ?u64 = null;
var logged_unread: u64 = 0;
var logged_quiet = false;

fn countText(buf: []u8) []const u8 {
    if (mode != .on or live == 0) return "";
    if (live > 99) return "99+";
    return std.fmt.bufPrint(buf, "{d}", .{live}) catch "";
}

pub fn bellWidth(hpad: usize) usize {
    if (mode == .off) return 0;
    var cb: [8]u8 = undefined;
    const t = countText(&cb);
    return wf.iconSize() + (if (t.len > 0) 6 + wf.strW(R_UI, t) else 0) + 2 * hpad;
}

/// Draw the bell at `x` on the bar (the bar's own surface is the target).
pub fn drawBell(x: usize, h: usize, hpad: usize) void {
    if (mode == .off) return;
    bell_x = x;
    bell_w = bellWidth(hpad);
    const p = wf.pal;
    const bg = if (list.open) p.surface_hi else p.surface;
    wf.fillRect(x, 0, bell_w, h -| p.border_w, bg);
    const icon = wf.iconSize();
    const ink = if (mode == .on and unread > 0) p.primary else p.text_muted;
    // Struck through while do not disturb is on: notices still come and
    // are counted, but only a critical one shows as a banner.
    wf.drawIcon(x + hpad, (h -| icon) / 2, icon, if (mode == .on and quiet) "bell-slash" else "bell", ink);
    var cb: [8]u8 = undefined;
    const t = countText(&cb);
    if (t.len > 0) wf.drawStrTrunc(x + hpad + icon + 6, (h -| wf.lineOf(R_UI)) / 2, R_UI, t, wf.strW(R_UI, t) + 2, ink, bg);
}

pub fn bellHit(lx: usize) bool {
    return mode != .off and bell_w > 0 and lx >= bell_x and lx < bell_x + bell_w;
}

pub fn logBell(cy: usize) void {
    if (mode == .off) return;
    logf("topbar: button bell cx={d} cy={d}", .{ bell_x + bell_w / 2, cy });
}

fn logCount() void {
    if (logged_count != null and logged_count.? == live and logged_unread == unread and logged_quiet == quiet and mode == .on) return;
    if (logged_quiet != quiet) logf("topbar: bell quiet={s}", .{if (quiet) "on" else "off"});
    logged_count = live;
    logged_unread = unread;
    logged_quiet = quiet;
    logf("topbar: notices n={d} unread={d}", .{ live, unread });
}

// ------------------------------------------------------------ reading

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

fn str(r: mshl.Record, k: []const u8) []const u8 {
    const v = r.get(k) orelse return "";
    return if (v == .str) v.str else "";
}
fn int(r: mshl.Record, k: []const u8) i64 {
    const v = r.get(k) orelse return 0;
    return if (v == .int) v.int else 0;
}

/// Read the rows into the entries. False when the service could not be
/// asked or answered with something that is not rows.
fn readRows() bool {
    const m = mem orelse return false;
    const text = nc.controlRows() orelse return false;
    var fba = std.heap.FixedBufferAllocator.init(&m.arena);
    var it = mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = undefined, .call = noHost });
    const v = it.parseData(text) catch return false;
    if (v != .list) return false;
    nentries = 0;
    for (v.list) |item| {
        if (nentries == max_entries) break;
        if (item != .record) continue;
        const r = item.record;
        const e = &m.entries[nentries];
        e.* = .{ .id = @intCast(@max(int(r, "id"), 0)) };
        e.title.set(str(r, "title"));
        e.body.set(str(r, "body"));
        e.icon.set(str(r, "icon"));
        const u = str(r, "urgency");
        e.urgency = if (std.mem.eql(u8, u, "low")) 0 else if (std.mem.eql(u8, u, "critical")) 2 else 1;
        if (r.get("progress")) |pv| switch (pv) {
            .float => |f| e.progress = @intFromFloat(std.math.clamp(f, 0, 1) * 1000),
            .int => |i| e.progress = @intCast(std.math.clamp(i, 0, 1) * 1000),
            else => {},
        };
        e.at = @intCast(@max(int(r, "at"), 0));
        const late = int(r, "late");
        if (late > 0) {
            var tb: [24]u8 = undefined;
            var lb: [40]u8 = undefined;
            e.late.set(nv.dueText(&lb, localecmds.timeAt(&tb, @divFloor(late, 1000))));
        }
        e.read = if (r.get("read")) |rv| rv == .bool and rv.bool else false;
        // No stamp is no banner: the bar never decides one for itself.
        e.banner = if (r.get("banner")) |bv| bv == .bool and bv.bool else false;
        if (r.get("origin")) |ov| if (ov == .record) {
            e.origin.set(str(ov.record, "name"));
            const kind = str(ov.record, "kind");
            e.system = std.mem.eql(u8, kind, "system") or std.mem.eql(u8, kind, "node");
            if (std.mem.eql(u8, kind, "node")) {
                e.node = @intCast(@max(int(ov.record, "node"), 0));
                var lb: [64]u8 = undefined;
                e.label.set(nv.originLabel(&lb, e.origin.get(), e.node));
            }
        };
        if (r.get("buttons")) |bv| if (bv == .list) for (bv.list) |b| {
            if (b != .record or e.nbuttons == 3) continue;
            e.buttons[e.nbuttons].id.set(str(b.record, "id"));
            e.buttons[e.nbuttons].label.set(str(b.record, "label"));
            e.nbuttons += 1;
        };
        nentries += 1;
    }
    return true;
}

/// One tick: ask the service what changed (one call), read the rows when
/// something did, and let banners whose time is up go. Whether the bell
/// needs drawing again.
pub fn service() bool {
    if (mode != .on) return false;
    const now = usys.nowMs();
    if (now -% last_poll < 90) return false;
    last_poll = now;
    var bell_dirty = false;
    const st = nc.controlChanges(serial) orelse {
        fail("it did not answer");
        return true;
    };
    if (st.serial != serial) {
        if (!readRows()) {
            fail("its list could not be read");
            return true;
        }
        serial = st.serial;
        if (st.live != live or st.unread != unread or st.quiet != quiet) bell_dirty = true;
        live = st.live;
        unread = st.unread;
        quiet = st.quiet;
        var rows: [max_entries]nv.Row = undefined;
        const m = mem.?;
        for (m.entries[0..nentries], 0..) |*e, i| rows[i] = .{ .id = e.id, .urgency = e.urgency, .buttons = e.nbuttons, .banner = e.banner };
        banners.observe(rows[0..nentries], now, list.open);
        logCount();
        if (list.open) renderList();
        layoutBanners(true);
    } else if (banners.tick(now)) layoutBanners(false);
    return bell_dirty;
}

// ------------------------------------------------------------ drawing

fn line() usize {
    return wf.lineOf(R_UI);
}
fn pad() usize {
    return @max(line() / 2, 8);
}
fn cardWidth() usize {
    return std.math.clamp(line() * 16, 300, wf.scanout_w -| 32);
}

/// An app's label and icon from its unit's `app {}` record, by the unit
/// name the service stamped; a unit with none is shown by its name.
fn originOf(e: *const Entry) struct { name: []const u8, icon: []const u8 } {
    const unit = e.origin.get();
    if (e.system) {
        const o = nv.systemOrigin(unit);
        return .{ .name = if (e.node != 0) e.label.get() else o.label, .icon = o.icon };
    }
    for (0..2) |attempt| {
        for (catalog.records[0..catalog.len]) |*r| {
            if (std.mem.eql(u8, std.mem.sliceTo(&r.unit, 0), unit)) return .{ .name = std.mem.sliceTo(&r.name, 0), .icon = std.mem.sliceTo(&r.icon, 0) };
        }
        // A name not in the catalog: read it once more (an application
        // the bar has not looked up yet), then take the unit's name.
        if (attempt == 0 and !catalog_read) {
            catalog_read = true;
            _ = catalog.refresh();
        } else break;
    }
    return .{ .name = unit, .icon = "bell" };
}

/// Where an entry's controls are, surface-local.
const Hits = struct {
    close: wf.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    body: wf.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    buttons: [3]wf.Rect = @splat(.{ .x = 0, .y = 0, .w = 0, .h = 0 }),
    nbuttons: u8 = 0,
};

fn bodyLines(banner: bool) usize {
    return if (banner) 2 else 3;
}

fn buttonsShown(e: *const Entry) bool {
    return e.nbuttons > 0;
}

/// The height an entry takes at width `w`.
fn entryHeight(e: *const Entry, w: usize, banner: bool) usize {
    const b = wf.brush();
    const inner = w -| 2 * pad();
    var lines: [3][]const u8 = undefined;
    const nl = if (e.body.len == 0) 0 else ui.paint.wrapText(b, e.body.get(), inner, lines[0..bodyLines(banner)]);
    var h = pad() + @max(line(), wf.iconSize()) + pad() / 2 + wf.lineOf(R_TITLE) + nl * line() + pad();
    if (e.progress != null) h += pad() / 2 + progressHeight();
    if (buttonsShown(e)) h += pad() / 2 + ui.paint.controlHeight(b);
    return h;
}

fn progressHeight() usize {
    return @max(line() / 5, 4);
}

/// Draw an entry at (x, y) of the current target, `w` wide, and say
/// where its controls are.
fn drawEntry(e: *const Entry, x: usize, y: usize, w: usize, banner: bool, bg: u32, hits: *Hits) void {
    const p = wf.pal;
    const P = pad();
    const icon = wf.iconSize();
    const head = @max(line(), icon);
    const o = originOf(e);
    hits.* = .{};
    // The origin: its application's icon and name, how long ago, and the
    // close control at the right.
    wf.drawIcon(x + P, y + P + (head -| icon) / 2, icon, o.icon, p.text_muted);
    var ab: [16]u8 = undefined;
    const ago = if (e.late.len > 0) e.late.get() else nv.ago(&ab, wallNow(), e.at);
    const close_x = x + w -| (P + icon);
    const ago_w = wf.strW(R_UI, ago);
    const name_x = x + P + icon + P / 2;
    wf.drawStrTrunc(name_x, y + P + (head -| line()) / 2, R_UI, o.name, close_x -| (name_x + ago_w + P), p.text_muted, bg);
    if (ago.len > 0) wf.drawStrTrunc(close_x -| (ago_w + P / 2), y + P + (head -| line()) / 2, R_UI, ago, ago_w + 2, p.text_muted, bg);
    wf.drawIcon(close_x, y + P + (head -| icon) / 2, icon, "x", p.text_muted);
    hits.close = .{ .x = close_x -| P / 2, .y = y + P / 2, .w = icon + P, .h = head + P };
    var cy = y + P + head + P / 2;
    // The title, with the notice's own icon before it when it names one.
    var tx = x + P;
    if (e.icon.len > 0 and ui.icons.parse(e.icon.get()) != null) {
        wf.drawIcon(tx, cy + (wf.lineOf(R_TITLE) -| icon) / 2, icon, e.icon.get(), p.title);
        tx += icon + P / 2;
    }
    wf.drawStrTrunc(tx, cy, R_TITLE, e.title.get(), x + w -| (tx + P), p.title, bg);
    cy += wf.lineOf(R_TITLE);
    if (e.body.len > 0) {
        const b = wf.brush();
        var lines: [3][]const u8 = undefined;
        const nl = ui.paint.wrapText(b, e.body.get(), w -| 2 * P, lines[0..bodyLines(banner)]);
        for (lines[0..nl], 0..) |l, i| {
            // The last line holds the rest of the body, cut with an ellipsis.
            const rest = if (i + 1 == nl) e.body.get()[@intFromPtr(l.ptr) - @intFromPtr(e.body.get().ptr) ..] else l;
            wf.drawStrTrunc(x + P, cy, R_UI, rest, w -| 2 * P, p.text, bg);
            cy += line();
        }
    }
    hits.body = .{ .x = x, .y = y, .w = w, .h = cy -| y };
    if (e.progress) |prog| {
        cy += P / 2;
        const bw = w -| 2 * P;
        const ph = progressHeight();
        wf.fillRoundRect(x + P, cy, bw, ph, ph / 2, p.surface_hi);
        const done = bw * @as(usize, prog) / 1000;
        if (done > 0) wf.fillRoundRect(x + P, cy, @max(done, ph), ph, ph / 2, p.primary);
        cy += ph;
    }
    if (buttonsShown(e)) {
        cy += P / 2;
        const b = wf.brush();
        var bx = x + P;
        for (e.buttons[0..e.nbuttons], 0..) |*btn, i| {
            const size = ui.paint.buttonSize(b, btn.label.get(), null);
            const bwid = @min(size.w, (x + w) -| (bx + P));
            if (bwid == 0) break;
            const r: ui.Rect = .{ .x = bx, .y = cy, .w = bwid, .h = size.h };
            ui.paint.button(b, r, btn.label.get(), null, .{ .primary = i == 0 });
            hits.buttons[i] = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
            hits.nbuttons = @intCast(i + 1);
            bx += bwid + P / 2;
        }
    }
}

fn inside(r: wf.Rect, x: usize, y: usize) bool {
    return r.w > 0 and x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}

// ------------------------------------------------------------ surfaces

const Surf = struct {
    surf: u64 = 0,
    cap: u64 = 0,
    va: u64 = 0,
    px: [*]volatile u32 = undefined,
    x: usize = 0,
    y: usize = 0,
    w: usize = 0,
    h: usize = 0,

    fn open(s: *Surf, x: usize, y: usize, w: usize, h: usize, flags: u64) bool {
        const cs = switch (usys.callTypedCap(shared.GpuReq, shared.GpuResp, wf.chan, .{ .create_surface = .{ .xy = shared.packPair(@intCast(x), @intCast(y)), .wh = shared.packPair(@intCast(w), @intCast(h)), .flags = flags } }, 0)) {
            .ok => |ok| ok,
            .err => return false,
        };
        const id = switch (cs.rep) {
            .created => |c| c.surface,
            else => return false,
        };
        if (cs.cap == 0) {
            destroy(id);
            return false;
        }
        const m = usys.shmMap(cs.cap);
        if (m.err != .ok) {
            destroy(id);
            _ = usys.capDrop(cs.cap);
            return false;
        }
        s.* = .{ .surf = id, .cap = cs.cap, .va = m.data[0], .px = @ptrFromInt(m.data[0]), .x = x, .y = y, .w = w, .h = h };
        return true;
    }

    fn close(s: *Surf) void {
        if (s.surf == 0) return;
        destroy(s.surf);
        if (s.va != 0) _ = usys.shmUnmap(s.va);
        if (s.cap != 0) _ = usys.capDrop(s.cap);
        s.* = .{};
    }

    fn commit(s: *const Surf) void {
        _ = usys.callTyped(shared.GpuReq, shared.GpuResp, wf.chan, .{ .commit = .{ .surface = s.surf, .xy = 0, .wh = shared.packPair(@intCast(s.w), @intCast(s.h)) } }, 0);
    }
};

fn destroy(id: u64) void {
    _ = usys.callTyped(shared.GpuReq, shared.GpuResp, wf.chan, .{ .destroy_surface = .{ .surface = id } }, 0);
}

// ------------------------------------------------------------ banners

const Banner = struct {
    id: u64 = 0,
    s: Surf = .{},
    hits: Hits = .{},
};
var shown: [nv.max_shown]Banner = @splat(.{});

fn bannerOf(surface: u64) ?*Banner {
    for (&shown) |*b| if (b.s.surf != 0 and b.s.surf == surface) return b;
    return null;
}

fn closeBanners() void {
    for (&shown) |*b| {
        if (b.s.surf != 0) logf("topbar: banner #{d} hidden", .{b.id});
        b.s.close();
        b.* = .{};
    }
}

/// Put the banners where the queue says: a surface per banner shown,
/// stacked newest on top, top right under the bar. A banner whose
/// notice changed is drawn again in place; one whose place changed is
/// made again there.
fn layoutBanners(content_changed: bool) void {
    if (top_refused) return;
    var heights: [nv.max_shown]usize = undefined;
    var ids: [nv.max_shown]u64 = undefined;
    var n: usize = 0;
    const w = cardWidth();
    for (banners.shown[0..banners.nshown]) |slot| {
        const e = entryOf(slot.id) orelse continue;
        ids[n] = slot.id;
        heights[n] = entryHeight(e, w, true);
        n += 1;
    }
    var rects: [nv.max_shown]nv.Rect = undefined;
    const work = wf.workArea();
    nv.stack(wf.scanout_w -| pad(), work.y + pad(), w, pad(), heights[0..n], rects[0..n]);
    // Surfaces no longer wanted go; one wanted at another place of the
    // same size moves there; one whose size changed is made again.
    for (&shown) |*b| {
        if (b.s.surf == 0) continue;
        const want: ?usize = for (ids[0..n], 0..) |id, i| {
            if (id == b.id) break i;
        } else null;
        if (want) |i| {
            const r = rects[i];
            if (r.w == b.s.w and r.h == b.s.h) {
                if (r.x != b.s.x or r.y != b.s.y) {
                    _ = usys.callTyped(shared.GpuReq, shared.GpuResp, wf.chan, .{ .move_surface = .{ .surface = b.s.surf, .xy = shared.packPair(@intCast(r.x), @intCast(r.y)) } }, 0);
                    b.s.x = r.x;
                    b.s.y = r.y;
                    logBanner(b);
                }
                continue;
            }
        } else logf("topbar: banner #{d} hidden", .{b.id});
        b.s.close();
        b.* = .{};
    }
    for (ids[0..n], 0..) |id, i| {
        const b = for (&shown) |*b| {
            if (b.s.surf != 0 and b.id == id) break b;
        } else null;
        if (b) |have| {
            if (content_changed) paintBanner(have);
            continue;
        }
        const slot = for (&shown) |*s| {
            if (s.s.surf == 0) break s;
        } else continue;
        const r = rects[i];
        if (!slot.s.open(r.x, r.y, r.w, r.h, shared.gpu_pointer_tracking | shared.gpu_rounded | shared.gpu_no_focus | shared.gpu_no_activate)) continue;
        // The top layer, through the seat's control endpoint. Refused,
        // the banner is not shown at all: an ordinary surface would be
        // covered by any window, and no banner is better than a hidden
        // one that seems to have been shown.
        const granted = switch (usys.callTyped(shared.GpuReq, shared.GpuResp, control, .{ .top_layer = .{ .surface = slot.s.surf } }, 0)) {
            .ok => |rep| rep == .ok,
            .err => false,
        };
        if (!granted) {
            slot.s.close();
            if (!top_refused) logf("topbar: the compositor refused the top layer; banners are not shown (the list still is)", .{});
            top_refused = true;
            return;
        }
        slot.id = id;
        paintBanner(slot);
        logBanner(slot);
    }
}

fn paintBanner(b: *Banner) void {
    const e = entryOf(b.id) orelse return;
    const saved = wf.retarget(b.s.px, b.s.w, b.s.h);
    defer wf.restoreTarget(saved);
    const p = wf.pal;
    wf.panel(0, 0, b.s.w, b.s.h, ui.shape.radius(b.s.w, b.s.h), p.surface, p.border, p.border_w);
    drawEntry(e, 0, 0, b.s.w, true, p.surface, &b.hits);
    b.s.commit();
}

fn logBanner(b: *const Banner) void {
    const sx = b.s.x;
    const sy = b.s.y;
    logf("topbar: banner #{d} at {d},{d} w={d} h={d}", .{ b.id, sx, sy, b.s.w, b.s.h });
    const h = b.hits;
    logf("topbar: banner #{d} close {d},{d} body {d},{d}", .{ b.id, sx + h.close.x + h.close.w / 2, sy + h.close.y + h.close.h / 2, sx + h.body.x + h.body.w / 2, sy + h.body.y + h.body.h / 2 });
    const e = entryOf(b.id) orelse return;
    for (h.buttons[0..h.nbuttons], 0..) |r, i| logf("topbar: banner #{d} button {s} {d},{d}", .{ b.id, e.buttons[i].id.get(), sx + r.x + r.w / 2, sy + r.y + r.h / 2 });
    // Who it says it came from, as drawn: a system source by what it is.
    if (e.node != 0) {
        logf("topbar: banner #{d} from node {d}: {s}", .{ b.id, e.node, originOf(e).name });
    } else if (e.system) logf("topbar: banner #{d} from the system: {s}", .{ b.id, originOf(e).name });
}

// ------------------------------------------------------------ the list

const List = struct {
    open: bool = false,
    s: Surf = .{},
    first: usize = 0,
    /// Entries drawn, and where (surface-local).
    drawn: [16]struct { id: u64, hits: Hits } = undefined,
    ndrawn: usize = 0,
    clear_all: wf.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// The do-not-disturb switch.
    quiet_sw: wf.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};
var list: List = .{};

pub fn listOpen() bool {
    return list.open;
}

/// The header: the title and Clear all, and under them the
/// do-not-disturb switch.
fn listHeader() usize {
    const ch = ui.paint.controlHeight(wf.brush());
    return pad() + ch + pad() / 2 + ch + pad() / 2;
}

const quiet_label = "Do not disturb";

/// Open the list under the bell: a popup that takes the focus, so a
/// click elsewhere or Escape closes it. Opening it is the user seeing
/// every notice: they are marked read, and the banners go.
pub fn openList() void {
    if (mode != .on or list.open) return;
    _ = nc.controlSeen(0);
    banners.clear();
    layoutBanners(false);
    const work = wf.workArea();
    const w = cardWidth();
    // As tall as what it holds, up to the work area: past that it scrolls.
    var natural = listHeader() + pad();
    if (nentries == 0) natural += 2 * line();
    if (mem) |m| for (m.entries[0..nentries]) |*e| {
        natural += entryHeight(e, w, false);
        if (natural >= work.h) break;
    };
    const h = @min(work.h -| 2 * pad(), natural);
    if (!list.s.open(wf.scanout_w -| (w + pad()), work.y + pad() / 2, w, h, shared.gpu_pointer_tracking | shared.gpu_rounded)) return;
    list.open = true;
    list.first = 0;
    catalog_read = false; // look the applications up again
    renderList();
    logf("topbar: list open n={d} at {d},{d} w={d} h={d}", .{ nentries, list.s.x, list.s.y, list.s.w, list.s.h });
    logListRows();
}

pub fn closeList() void {
    if (!list.open) return;
    list.s.close();
    list.open = false;
    logf("topbar: list closed", .{});
}

pub fn toggleList() void {
    if (list.open) closeList() else openList();
}

fn renderList() void {
    if (!list.open) return;
    const saved = wf.retarget(list.s.px, list.s.w, list.s.h);
    defer wf.restoreTarget(saved);
    const p = wf.pal;
    const w = list.s.w;
    const h = list.s.h;
    wf.panel(0, 0, w, h, ui.shape.radius(w, h), p.surface, p.border, p.border_w);
    const P = pad();
    const b = wf.brush();
    const ch = ui.paint.controlHeight(b);
    wf.drawStrTrunc(P, P + (ch -| wf.lineOf(R_TITLE)) / 2, R_TITLE, "Notices", w / 2, p.title, p.surface);
    list.clear_all = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    if (nentries > 0) {
        const size = ui.paint.buttonSize(b, "Clear all", null);
        const r: ui.Rect = .{ .x = w -| (P + size.w), .y = P, .w = size.w, .h = size.h };
        ui.paint.button(b, r, "Clear all", null, .{ .quiet = true });
        list.clear_all = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    }
    {
        // Do not disturb: the service's preference, asked for there.
        const sw = ui.paint.toggleSize(b, quiet_label, false);
        const r: ui.Rect = .{ .x = P, .y = P + ch + P / 2, .w = @min(sw.w, w -| 2 * P), .h = sw.h };
        ui.paint.toggle(b, r, quiet_label, .{ .on = quiet, .ground = p.surface });
        list.quiet_sw = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
    }
    var y = listHeader();
    list.ndrawn = 0;
    if (nentries == 0) {
        wf.drawStrTrunc(P, y + P, R_UI, "No notices", w -| 2 * P, p.text_muted, p.surface);
    }
    const m = mem orelse return;
    if (list.first >= nentries) list.first = nentries -| 1;
    var i = list.first;
    while (i < nentries and list.ndrawn < list.drawn.len) : (i += 1) {
        const e = &m.entries[i];
        const eh = entryHeight(e, w, false);
        if (y + eh > h -| P / 2 and list.ndrawn > 0) break;
        wf.fillRect(P, y, w -| 2 * P, p.border_w, p.border);
        const slot = &list.drawn[list.ndrawn];
        slot.id = e.id;
        drawEntry(e, 0, y, w, false, p.surface, &slot.hits);
        list.ndrawn += 1;
        y += eh;
    }
    if (list.first > 0 or list.first + list.ndrawn < nentries) {
        // How far down the list this is: a thin bar at the right edge.
        ui.paint.listScrollbar(b, .{ .x = w -| 6, .y = listHeader(), .w = 4, .h = h -| listHeader() -| P }, list.ndrawn, nentries, list.first, p.surface);
    }
    list.s.commit();
}

fn logListRows() void {
    const m = mem orelse return;
    _ = m;
    if (list.clear_all.w > 0) logf("topbar: list clear-all {d},{d}", .{ list.s.x + list.clear_all.x + list.clear_all.w / 2, list.s.y + list.clear_all.y + list.clear_all.h / 2 });
    if (list.quiet_sw.w > 0) logf("topbar: list quiet {d},{d} on={}", .{ list.s.x + list.quiet_sw.x + list.quiet_sw.h, list.s.y + list.quiet_sw.y + list.quiet_sw.h / 2, quiet });
    for (list.drawn[0..list.ndrawn]) |d| {
        const h = d.hits;
        logf("topbar: list #{d} clear {d},{d} body {d},{d}", .{ d.id, list.s.x + h.close.x + h.close.w / 2, list.s.y + h.close.y + h.close.h / 2, list.s.x + h.body.x + h.body.w / 2, list.s.y + h.body.y + h.body.h / 2 });
    }
}

// ------------------------------------------------------------ input

pub fn owns(surface: u64) bool {
    return surface != 0 and (bannerOf(surface) != null or (list.open and list.s.surf == surface));
}

var prev_down = false;

/// What the bar should do after a pointer event on one of these.
pub const Outcome = enum { none, bell };

/// A pointer event on a banner or on the list.
pub fn pointer(surface: u64, screen_x: ?usize, screen_y: ?usize, lx: usize, ly: usize, btn: u64) Outcome {
    const down = btn & 1 != 0;
    const press = down and !prev_down;
    prev_down = down;
    const wheel = shared.ptrWheel(btn);
    if (bannerOf(surface)) |b| {
        const x = if (screen_x) |sx| sx -| b.s.x else lx;
        const y = if (screen_y) |sy| sy -| b.s.y else ly;
        const over = screen_x != null and screen_x.? != 0xffff and x < b.s.w and y < b.s.h;
        banners.hover(if (over) b.id else null, usys.nowMs());
        if (!press or !over) return .none;
        return bannerPress(b, x, y);
    }
    if (!(list.open and list.s.surf == surface)) return .none;
    const x = if (screen_x) |sx| sx -| list.s.x else lx;
    const y = if (screen_y) |sy| sy -| list.s.y else ly;
    if (wheel != 0) {
        if (wheel > 0) list.first -|= 1 else if (list.first + list.ndrawn < nentries) list.first += 1;
        renderList();
        logListRows();
        return .none;
    }
    if (!press) return .none;
    return listPress(x, y);
}

fn bannerPress(b: *Banner, x: usize, y: usize) Outcome {
    const id = b.id;
    const e = entryOf(id) orelse return .none;
    if (inside(b.hits.close, x, y)) {
        // The banner goes; the notice stays in the list, unread.
        banners.hide(id);
        logf("topbar: banner #{d} closed", .{id});
        layoutBanners(false);
        return .none;
    }
    for (b.hits.buttons[0..b.hits.nbuttons], 0..) |r, i| {
        if (!inside(r, x, y)) continue;
        const outcome = nc.controlPress(id, e.buttons[i].id.get());
        logf("topbar: pressed #{d} button {s} accepted={}", .{ id, e.buttons[i].id.get(), outcome == .done });
        if (outcome == .gone) fail("it did not answer");
        banners.hide(id);
        layoutBanners(false);
        return .bell;
    }
    if (inside(b.hits.body, x, y)) {
        _ = nc.controlSeen(id);
        banners.hide(id);
        logf("topbar: banner #{d} opened", .{id});
        layoutBanners(false);
        if (!e.system) openApp(e.origin.get());
        return .bell;
    }
    return .none;
}

fn listPress(x: usize, y: usize) Outcome {
    if (inside(list.quiet_sw, x, y)) {
        const outcome = nc.controlSetQuiet(!quiet);
        logf("topbar: do not disturb {s} accepted={}", .{ if (!quiet) "on" else "off", outcome == .done });
        if (outcome == .gone) fail("it did not answer");
        last_poll = 0;
        return .bell;
    }
    if (inside(list.clear_all, x, y)) {
        const m = mem orelse return .none;
        var n: usize = 0;
        // Every notice: the service is asked for each, by its id.
        var ids: [max_entries]u64 = undefined;
        for (m.entries[0..nentries], 0..) |*e, i| ids[i] = e.id;
        for (ids[0..nentries]) |id| {
            if (nc.controlDismiss(id) == .done) n += 1;
        }
        logf("topbar: list cleared all ({d})", .{n});
        last_poll = 0;
        return .bell;
    }
    for (list.drawn[0..list.ndrawn]) |d| {
        if (inside(d.hits.close, x, y)) {
            const ok = nc.controlDismiss(d.id) == .done;
            logf("topbar: list cleared #{d} accepted={}", .{ d.id, ok });
            last_poll = 0;
            return .bell;
        }
        const e = entryOf(d.id) orelse continue;
        for (d.hits.buttons[0..d.hits.nbuttons], 0..) |r, i| {
            if (!inside(r, x, y)) continue;
            const outcome = nc.controlPress(d.id, e.buttons[i].id.get());
            logf("topbar: pressed #{d} button {s} accepted={}", .{ d.id, e.buttons[i].id.get(), outcome == .done });
            last_poll = 0;
            return .bell;
        }
        if (inside(d.hits.body, x, y)) {
            logf("topbar: list opened #{d}", .{d.id});
            var unit: [24]u8 = undefined;
            const name = e.origin.get();
            @memcpy(unit[0..name.len], name);
            const system = e.system;
            closeList();
            if (!system) openApp(unit[0..name.len]);
            return .bell;
        }
    }
    return .none;
}

/// Bring the application up (as the dock does: a restore of its window,
/// else a start through the session's init). A unit with no application
/// record has no window to show, and nothing is started for it.
fn openApp(unit: []const u8) void {
    if (!catalog_read) {
        catalog_read = true;
        _ = catalog.refresh();
    }
    for (catalog.records[0..catalog.len]) |*r| {
        if (!std.mem.eql(u8, std.mem.sliceTo(&r.unit, 0), unit)) continue;
        const ok = apps.activate(r, wf.display);
        logf("topbar: notice opened {s} ok={}", .{ unit, ok });
        return;
    }
}

/// A key while the list has the focus: Escape closes it.
pub fn key(ch: u8) bool {
    if (!list.open) return false;
    if (ch == 27) {
        closeList();
        return true;
    }
    return false;
}

/// A surface of ours lost the focus: the list closes, as a menu does.
pub fn focusLost(surface: u64) bool {
    if (list.open and list.s.surf == surface) {
        closeList();
        return true;
    }
    return false;
}

/// The bar is going, or its size is changing: every surface of ours goes.
pub fn closeAll() void {
    closeList();
    closeBanners();
    banners.clear();
}

/// After a change of scale or output, banners are made again at the new
/// sizes the next time the list moves.
pub fn relayout() void {
    closeBanners();
    layoutBanners(false);
}
