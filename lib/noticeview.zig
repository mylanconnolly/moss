//! noticeview — what the top bar shows of the session's notices, as
//! logic the host can test: which notices have a banner and for how long,
//! where the banners stack, and how long ago a notice came.
//! user/barnotices.zig draws it.
//!
//! The banner rules (round 2; the stamp, round 3):
//! - Whether a notice may banner at all is the service's stamp on its
//!   row (`banner`: lib/notice.zig `mayBanner`, from its urgency, do not
//!   disturb and the muted sources), never decided again here.
//! - A notice the bar has not seen before whose row may banner gets a
//!   banner, unless the list is open (then it is in the list, seen
//!   there). Notices already there when the bar starts (read back from
//!   the history) do not.
//! - A banner showing or waiting whose row stops being stamped (do not
//!   disturb turned on, its source muted) goes at once.
//! - At most `max_shown` banners at once, newest on top; more wait in
//!   arrival order. A banner hides `banner_ms` after it appears, one
//!   with buttons `question_ms` after; a `critical` one stays until it
//!   is hidden by the user. While the
//!   pointer is over a banner its time stands still, and it has at least
//!   `resume_ms` left when the pointer leaves.
//! - An update to a notice (the same id: a key) whose banner is showing
//!   changes it in place: no new banner, the time is not restarted. An
//!   update to one whose banner has gone shows it again only when it may
//!   banner and its urgency rose, or it gained buttons (a question
//!   should be seen); a progress that moved does not. One showing that
//!   becomes critical stays, as a critical one does.
//! - A notice that leaves the list (answered, dismissed, cleared,
//!   expired) loses its banner, or its place in the queue, at once.

const std = @import("std");
const notice = @import("notice.zig");

pub const max_shown = 3;
pub const banner_ms: u64 = 5000;
/// A question (a banner with buttons) stays longer: it wants an answer.
pub const question_ms: u64 = 15000;
pub const resume_ms: u64 = 1500;
pub const max_known = 256;
pub const max_queue = 32;

/// What the rules read of a live notice.
pub const Row = struct {
    id: u64,
    /// 0 low, 1 normal, 2 critical (lib/notice.zig's Urgency).
    urgency: u8,
    /// Buttons it offers now (none once its poster has gone).
    buttons: u8,
    /// The service's stamp: whether it may show as a banner now.
    banner: bool,
};

const Known = struct { id: u64, urgency: u8, buttons: u8 };

pub const Slot = struct {
    id: u64,
    /// When it hides (monotonic ms); 0: it stays (critical).
    deadline: u64,
    /// Time left, frozen while the pointer is over it.
    paused_left: ?u64 = null,
};

fn kindOf(r: Row) u8 {
    if (r.urgency >= 2) return 2;
    return if (r.buttons > 0) 1 else 0;
}

pub const Banners = struct {
    known: [max_known]Known = undefined,
    nknown: usize = 0,
    /// Newest first: index 0 is the top of the stack.
    shown: [max_shown]Slot = undefined,
    nshown: usize = 0,
    queue: [max_queue]u64 = undefined,
    nqueue: usize = 0,
    /// The first list read only learns what is there.
    primed: bool = false,
    /// Critical ids among the queued (they stay when shown).
    urgent: [max_queue]u8 = undefined,

    fn knownOf(b: *Banners, id: u64) ?*Known {
        for (b.known[0..b.nknown]) |*k| if (k.id == id) return k;
        return null;
    }

    pub fn isShown(b: *const Banners, id: u64) bool {
        for (b.shown[0..b.nshown]) |s| if (s.id == id) return true;
        return false;
    }

    fn queued(b: *const Banners, id: u64) bool {
        for (b.queue[0..b.nqueue]) |q| if (q == id) return true;
        return false;
    }

    fn enqueue(b: *Banners, id: u64, kind: u8) void {
        if (b.isShown(id) or b.queued(id)) return;
        if (b.nqueue == max_queue) {
            // The oldest waiting gives way: it is in the list.
            std.mem.copyForwards(u64, b.queue[0 .. max_queue - 1], b.queue[1..max_queue]);
            std.mem.copyForwards(u8, b.urgent[0 .. max_queue - 1], b.urgent[1..max_queue]);
            b.nqueue -= 1;
        }
        b.queue[b.nqueue] = id;
        b.urgent[b.nqueue] = kind;
        b.nqueue += 1;
    }

    fn unqueue(b: *Banners, id: u64) void {
        var i: usize = 0;
        while (i < b.nqueue) {
            if (b.queue[i] == id) {
                std.mem.copyForwards(u64, b.queue[i .. b.nqueue - 1], b.queue[i + 1 .. b.nqueue]);
                std.mem.copyForwards(u8, b.urgent[i .. b.nqueue - 1], b.urgent[i + 1 .. b.nqueue]);
                b.nqueue -= 1;
            } else i += 1;
        }
    }

    /// Take a banner away (the user closed it, pressed a button on it,
    /// or opened its application; or its notice left the list).
    pub fn hide(b: *Banners, id: u64) void {
        b.unqueue(id);
        var i: usize = 0;
        while (i < b.nshown) {
            if (b.shown[i].id == id) {
                std.mem.copyForwards(Slot, b.shown[i .. b.nshown - 1], b.shown[i + 1 .. b.nshown]);
                b.nshown -= 1;
            } else i += 1;
        }
    }

    /// Hide every banner and forget the queue: the list opened.
    pub fn clear(b: *Banners) void {
        b.nshown = 0;
        b.nqueue = 0;
    }

    /// The list as it is now. `list_open`: new notices are seen in the
    /// list and get no banner.
    pub fn observe(b: *Banners, rows: []const Row, now: u64, list_open: bool) void {
        // What left the list goes, with its banner.
        var i: usize = 0;
        while (i < b.nknown) {
            const id = b.known[i].id;
            const still = for (rows) |r| {
                if (r.id == id) break true;
            } else false;
            if (still) {
                i += 1;
                continue;
            }
            b.hide(id);
            b.known[i] = b.known[b.nknown - 1];
            b.nknown -= 1;
        }
        // The service lists newest first: queue the oldest first.
        var ri = rows.len;
        while (ri > 0) {
            ri -= 1;
            const r = rows[ri];
            if (b.knownOf(r.id)) |k| {
                const rose = r.urgency > k.urgency;
                const asks = k.buttons == 0 and r.buttons > 0;
                if (!r.banner) {
                    // The stamp was withdrawn: its banner goes.
                    if (b.isShown(r.id) or b.queued(r.id)) b.hide(r.id);
                } else if (b.isShown(r.id) and r.urgency >= 2 and k.urgency < 2) {
                    // Showing, and now critical: it stays, as a critical
                    // one does (a machine's failure that became serious).
                    for (b.shown[0..b.nshown]) |*sl| if (sl.id == r.id) {
                        sl.deadline = 0;
                        sl.paused_left = null;
                    };
                } else if (!b.isShown(r.id) and (rose or asks) and !list_open and b.primed) b.enqueue(r.id, kindOf(r));
                k.urgency = r.urgency;
                k.buttons = r.buttons;
                continue;
            }
            if (b.nknown == max_known) continue; // the list holds at most 200
            b.known[b.nknown] = .{ .id = r.id, .urgency = r.urgency, .buttons = r.buttons };
            b.nknown += 1;
            if (b.primed and !list_open and r.banner) b.enqueue(r.id, kindOf(r));
        }
        b.primed = true;
        b.promote(now);
    }

    fn promote(b: *Banners, now: u64) void {
        while (b.nshown < max_shown and b.nqueue > 0) {
            const id = b.queue[0];
            const kind = b.urgent[0];
            std.mem.copyForwards(u64, b.queue[0 .. b.nqueue - 1], b.queue[1..b.nqueue]);
            std.mem.copyForwards(u8, b.urgent[0 .. b.nqueue - 1], b.urgent[1..b.nqueue]);
            b.nqueue -= 1;
            // The newest on top.
            std.mem.copyBackwards(Slot, b.shown[1 .. b.nshown + 1], b.shown[0..b.nshown]);
            b.shown[0] = .{ .id = id, .deadline = switch (kind) {
                2 => 0,
                1 => now + question_ms,
                else => now + banner_ms,
            } };
            b.nshown += 1;
        }
    }

    /// Time passes: banners whose time is up hide, and the waiting take
    /// their places. Whether anything changed.
    pub fn tick(b: *Banners, now: u64) bool {
        const before_shown = b.nshown;
        const before_first: u64 = if (b.nshown > 0) b.shown[0].id else 0;
        var i: usize = 0;
        while (i < b.nshown) {
            const s = b.shown[i];
            if (s.deadline != 0 and s.paused_left == null and now >= s.deadline) {
                std.mem.copyForwards(Slot, b.shown[i .. b.nshown - 1], b.shown[i + 1 .. b.nshown]);
                b.nshown -= 1;
            } else i += 1;
        }
        b.promote(now);
        return b.nshown != before_shown or (b.nshown > 0 and b.shown[0].id != before_first);
    }

    /// The pointer is over banner `id` (or none): its time stands still.
    pub fn hover(b: *Banners, id: ?u64, now: u64) void {
        for (b.shown[0..b.nshown]) |*s| {
            const over = id != null and s.id == id.?;
            if (over and s.paused_left == null and s.deadline != 0) {
                s.paused_left = s.deadline -| now;
            } else if (!over and s.paused_left != null) {
                s.deadline = now + @max(s.paused_left.?, resume_ms);
                s.paused_left = null;
            }
        }
    }
};

pub const Rect = struct { x: usize, y: usize, w: usize, h: usize };

/// Where the banners go: right-aligned at `right`, the first (newest)
/// at `top`, each `gap` below the one above.
pub fn stack(right: usize, top: usize, w: usize, gap: usize, heights: []const usize, out: []Rect) void {
    var y = top;
    for (heights, 0..) |h, i| {
        if (i >= out.len) break;
        out[i] = .{ .x = right -| w, .y = y, .w = w, .h = h };
        y += h + gap;
    }
}

/// How long ago, in a few characters: "now", "5 min", "3 h", "2 d";
/// empty when the time is not known (0, or later than now: a clock that
/// was set since).
///
/// Both are notice stamps (lib/notice.zig, "stamps"): wall time, or
/// uptime while the machine did not know the time. An age is never
/// measured from one to the other: a notice posted before the time was
/// known and not yet given its wall time shows no age, not 20,000 days.
pub fn ago(buf: []u8, now_ms: u64, at_ms: u64) []const u8 {
    if (at_ms > now_ms + 60_000) return "";
    const s = (notice.ageMs(now_ms, at_ms) orelse return "") / 1000;
    if (s < 60) return "now";
    if (s < 3600) return std.fmt.bufPrint(buf, "{d} min", .{s / 60}) catch "";
    if (s < 86400) return std.fmt.bufPrint(buf, "{d} h", .{s / 3600}) catch "";
    return std.fmt.bufPrint(buf, "{d} d", .{s / 86400}) catch "";
}

/// What is drawn in place of how long ago for a notice set for a later
/// time that came due late (the session was down at its time, or the
/// clock was set past it): "was due 7:00 AM", the time as the session's
/// locale and zone write it; "was due earlier" without one.
pub fn dueText(buf: []u8, clock: ?[]const u8) []const u8 {
    const c = clock orelse return "was due earlier";
    if (c.len == 0) return "was due earlier";
    return std.fmt.bufPrint(buf, "was due {s}", .{c}) catch "was due earlier";
}

test "a late notice says when it was due" {
    var b: [40]u8 = undefined;
    try std.testing.expectEqualStrings("was due 7:00 AM", dueText(&b, "7:00 AM"));
    try std.testing.expectEqualStrings("was due earlier", dueText(&b, null));
}

// ------------------------------------------------------------ tests

const testing = std.testing;

fn ids(b: *const Banners, out: []u64) []u64 {
    for (b.shown[0..b.nshown], 0..) |s, i| out[i] = s.id;
    return out[0..b.nshown];
}

/// How the bar names a notice of origin `system`: the unit that posted
/// it (the hub's stamp, or `home` for the session's own) by what it is,
/// with an icon. Never the notice's own word, and never an application
/// of the session that happens to share a unit's name (a system unit
/// is not looked up among the session's applications).
pub fn systemOrigin(name: []const u8) struct { label: []const u8, icon: []const u8 } {
    const is = std.mem.eql;
    if (is(u8, name, "net") or std.mem.startsWith(u8, name, "net-")) return .{ .label = "Network", .icon = "network" };
    if (is(u8, name, "init")) return .{ .label = "System", .icon = "activity" };
    if (is(u8, name, "thermal")) return .{ .label = "Temperature", .icon = "activity" };
    if (is(u8, name, "home")) return .{ .label = "Storage", .icon = "disks" };
    return .{ .label = name, .icon = "shield" };
}

/// The name drawn for a machine notice: what posted it, by what it is
/// (`systemOrigin`), and for one from another node, which node, as this
/// machine's hub stamped it ("Network on node 2"). Into `buf`.
pub fn originLabel(buf: []u8, name: []const u8, node: u64) []const u8 {
    const o = systemOrigin(name);
    if (node == 0) return o.label;
    return std.fmt.bufPrint(buf, "{s} on node {d}", .{ o.label, node }) catch o.label;
}

test "another node's machine notice names the node" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Network on node 2", originLabel(&b, "net", 2));
    try std.testing.expectEqualStrings("Network", originLabel(&b, "net", 0));
    try std.testing.expectEqualStrings("battery on node 12", originLabel(&b, "battery", 12));
}

test "a showing banner that becomes critical stays" {
    var b: Banners = .{};
    b.observe(&.{}, 0, false);
    b.observe(&.{.{ .id = 7, .urgency = 1, .buttons = 0, .banner = true }}, 1000, false);
    try std.testing.expect(b.isShown(7));
    b.observe(&.{.{ .id = 7, .urgency = 2, .buttons = 0, .banner = true }}, 2000, false);
    _ = b.tick(1000 + banner_ms + 1);
    try std.testing.expect(b.isShown(7));
    _ = b.tick(1_000_000);
    try std.testing.expect(b.isShown(7));
}

test "a system source is named by what it is" {
    try std.testing.expectEqualStrings("Network", systemOrigin("net").label);
    try std.testing.expectEqualStrings("Network", systemOrigin("net-rp1").label);
    try std.testing.expectEqualStrings("System", systemOrigin("init").label);
    try std.testing.expectEqualStrings("Storage", systemOrigin("home").label);
    try std.testing.expectEqualStrings("hubcheck", systemOrigin("hubcheck").label);
    try std.testing.expectEqualStrings("netx", systemOrigin("netx").label);
    try std.testing.expectEqualStrings("network", systemOrigin("net").icon);
}

test "what was there at the start gets no banner; a new normal one does, and hides after its time" {
    var b: Banners = .{};
    b.observe(&.{.{ .id = 1, .urgency = 1, .buttons = 0, .banner = true }}, 0, false);
    try testing.expectEqual(@as(usize, 0), b.nshown);
    b.observe(&.{ .{ .id = 1, .urgency = 1, .buttons = 0, .banner = true }, .{ .id = 2, .urgency = 1, .buttons = 0, .banner = true }, .{ .id = 3, .urgency = 0, .buttons = 0, .banner = false } }, 100, false);
    var buf: [3]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{2}, ids(&b, &buf));
    try testing.expect(!b.tick(100 + banner_ms - 1));
    try testing.expect(b.tick(100 + banner_ms));
    try testing.expectEqual(@as(usize, 0), b.nshown);
}

test "three at most, newest on top; the rest wait their turn" {
    var b: Banners = .{};
    b.observe(&.{}, 0, false);
    var rows: [5]Row = undefined;
    for (&rows, 0..) |*r, i| r.* = .{ .id = 5 - i, .urgency = 1, .buttons = 0, .banner = true };
    b.observe(&rows, 0, false);
    var buf: [3]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{ 3, 2, 1 }, ids(&b, &buf));
    try testing.expectEqual(@as(usize, 2), b.nqueue);
    b.hide(2);
    _ = b.tick(10);
    try testing.expectEqualSlices(u64, &.{ 4, 3, 1 }, ids(&b, &buf));
    // Their times run out together; 5 comes up.
    _ = b.tick(banner_ms);
    try testing.expectEqualSlices(u64, &.{ 5, 4 }, ids(&b, &buf));
}

test "a critical banner stays; the pointer stops a banner's time" {
    var b: Banners = .{};
    b.observe(&.{}, 0, false);
    b.observe(&.{ .{ .id = 8, .urgency = 1, .buttons = 0, .banner = true }, .{ .id = 7, .urgency = 2, .buttons = 0, .banner = true } }, 0, false);
    b.hover(8, 1000);
    _ = b.tick(banner_ms * 3);
    var buf: [3]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{ 8, 7 }, ids(&b, &buf));
    b.hover(null, banner_ms * 3);
    // It had 4 s left; it gets them back.
    _ = b.tick(banner_ms * 3 + 3999);
    try testing.expect(b.isShown(8));
    _ = b.tick(banner_ms * 3 + 4000);
    try testing.expect(!b.isShown(8));
    try testing.expect(b.isShown(7));
}

test "an update by key: in place while shown; again only when it rose or asks" {
    var b: Banners = .{};
    b.observe(&.{}, 0, false);
    b.observe(&.{.{ .id = 4, .urgency = 1, .buttons = 0, .banner = true }}, 0, false);
    // A progress moving: the same row again. No restart.
    b.observe(&.{.{ .id = 4, .urgency = 1, .buttons = 0, .banner = true }}, 4000, false);
    _ = b.tick(banner_ms);
    try testing.expect(!b.isShown(4));
    // Gone; another progress step does not bring it back.
    b.observe(&.{.{ .id = 4, .urgency = 1, .buttons = 0, .banner = true }}, 6000, false);
    try testing.expect(!b.isShown(4));
    // It became a question: it does, for a question's time.
    b.observe(&.{.{ .id = 4, .urgency = 1, .buttons = 2, .banner = true }}, 7000, false);
    try testing.expect(b.isShown(4));
    _ = b.tick(7000 + banner_ms);
    try testing.expect(b.isShown(4));
    _ = b.tick(7000 + question_ms);
    try testing.expect(!b.isShown(4));
    b.observe(&.{.{ .id = 4, .urgency = 1, .buttons = 2, .banner = true }}, 21000, false);
    b.hide(4);
    // A low one that turns critical comes up too.
    b.observe(&.{ .{ .id = 4, .urgency = 1, .buttons = 2, .banner = true }, .{ .id = 5, .urgency = 0, .buttons = 0, .banner = false } }, 8000, false);
    try testing.expect(!b.isShown(5));
    b.observe(&.{ .{ .id = 4, .urgency = 1, .buttons = 2, .banner = true }, .{ .id = 5, .urgency = 2, .buttons = 0, .banner = true } }, 9000, false);
    try testing.expect(b.isShown(5));
}

test "a notice that leaves the list takes its banner; with the list open nothing banners" {
    var b: Banners = .{};
    b.observe(&.{}, 0, false);
    b.observe(&.{ .{ .id = 1, .urgency = 1, .buttons = 0, .banner = true }, .{ .id = 2, .urgency = 1, .buttons = 0, .banner = true } }, 0, false);
    b.observe(&.{.{ .id = 2, .urgency = 1, .buttons = 0, .banner = true }}, 10, false);
    var buf: [3]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{2}, ids(&b, &buf));
    b.observe(&.{ .{ .id = 2, .urgency = 1, .buttons = 0, .banner = true }, .{ .id = 3, .urgency = 1, .buttons = 0, .banner = true } }, 20, true);
    try testing.expectEqualSlices(u64, &.{2}, ids(&b, &buf));
    // Seen in the list: closing it does not banner 3 after the fact.
    b.observe(&.{ .{ .id = 2, .urgency = 1, .buttons = 0, .banner = true }, .{ .id = 3, .urgency = 1, .buttons = 0, .banner = true } }, 30, false);
    try testing.expect(!b.isShown(3));
    // Nothing grows: a thousand notices come and go.
    for (0..1000) |i| {
        b.observe(&.{.{ .id = 100 + i, .urgency = 1, .buttons = 0, .banner = true }}, 40 + i, false);
        _ = b.tick(40 + i);
    }
    try testing.expect(b.nknown <= 1);
    try testing.expect(b.nshown <= max_shown and b.nqueue == 0);
}

test "the bar obeys the service's stamp: none without it, and gone when it is withdrawn" {
    var b: Banners = .{};
    b.observe(&.{}, 0, false);
    // Do not disturb: a normal notice is listed but not stamped.
    b.observe(&.{.{ .id = 1, .urgency = 1, .buttons = 0, .banner = false }}, 0, false);
    try testing.expect(!b.isShown(1));
    // A critical one is (the service stamps it through quiet).
    b.observe(&.{ .{ .id = 2, .urgency = 2, .buttons = 0, .banner = true }, .{ .id = 1, .urgency = 1, .buttons = 0, .banner = false } }, 10, false);
    try testing.expect(b.isShown(2));
    // The stamp alone decides: a low row stamped would banner.
    b.observe(&.{ .{ .id = 3, .urgency = 0, .buttons = 0, .banner = true }, .{ .id = 2, .urgency = 2, .buttons = 0, .banner = true }, .{ .id = 1, .urgency = 1, .buttons = 0, .banner = false } }, 20, false);
    try testing.expect(b.isShown(3));
    // Quiet turned on (or a source muted) while a banner shows: it goes.
    b.observe(&.{ .{ .id = 3, .urgency = 0, .buttons = 0, .banner = false }, .{ .id = 2, .urgency = 2, .buttons = 0, .banner = true }, .{ .id = 1, .urgency = 1, .buttons = 0, .banner = false } }, 30, false);
    try testing.expect(!b.isShown(3));
    try testing.expect(b.isShown(2));
    // Turned off again: what was kept quiet does not banner after the fact.
    b.observe(&.{ .{ .id = 3, .urgency = 0, .buttons = 0, .banner = true }, .{ .id = 2, .urgency = 2, .buttons = 0, .banner = true }, .{ .id = 1, .urgency = 1, .buttons = 0, .banner = true } }, 40, false);
    try testing.expect(!b.isShown(1) and !b.isShown(3));
    // A quiet question that gains buttons stays quiet.
    b.observe(&.{.{ .id = 9, .urgency = 1, .buttons = 0, .banner = false }}, 50, false);
    b.observe(&.{.{ .id = 9, .urgency = 1, .buttons = 2, .banner = false }}, 60, false);
    try testing.expect(!b.isShown(9));
}

test "stacking, and how long ago" {
    var out: [3]Rect = undefined;
    stack(1900, 60, 400, 8, &.{ 100, 120, 90 }, &out);
    try testing.expectEqual(Rect{ .x = 1500, .y = 60, .w = 400, .h = 100 }, out[0]);
    try testing.expectEqual(@as(usize, 168), out[1].y);
    try testing.expectEqual(@as(usize, 296), out[2].y);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("now", ago(&buf, 100_000, 90_000));
    try testing.expectEqualStrings("5 min", ago(&buf, 400_000, 100_000));
    try testing.expectEqualStrings("2 h", ago(&buf, 7_300_000, 100_000));
    try testing.expectEqualStrings("3 d", ago(&buf, 3 * 86_400_000 + 1, 1));
    try testing.expectEqualStrings("", ago(&buf, 100, 0));
    // Stamps by uptime (the time not known): an age among themselves,
    // none across the time becoming known.
    const up = notice.uptime_mark;
    try testing.expectEqualStrings("5 min", ago(&buf, up | 400_000, up | 100_000));
    try testing.expectEqualStrings("", ago(&buf, 1_797_000_138_000, up | 7_900));
    try testing.expectEqualStrings("", ago(&buf, up | 9_000, 1_797_000_138_000));
}
