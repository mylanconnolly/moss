//! The machine's lists of known-bad sites, from a script: `site-check
//! HOST-OR-URL` asks the list service (user/sitecheck.zig) whether a site
//! is on a list; `site-lists` reads every list's state; and, on the
//! service's control end, which only an administrator's session holds,
//! `site-list-enable`, `site-list-add`, `site-list-remove` and
//! `site-lists-update`. A program given no list service still gets an
//! answer from `site-check`: `unavailable`, `not-given` — protection is
//! off, and says so, rather than every site looking clean.
const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const Value = mshl.Value;

pub const command_names = [_][]const u8{ "site-check", "site-lists", "site-list-enable", "site-list-add", "site-list-remove", "site-lists-update" };

/// One end of the service, registered for this program and with a
/// buffer, made on first use.
const End = struct {
    given: u64 = 0,
    mine: u64 = 0,
    buf: [*]u8 = undefined,

    fn ready(e: *End) bool {
        if (e.mine != 0) return true;
        if (e.given == 0) return false;
        const reg = usys.callTypedCap(shared.SiteReq, shared.SiteResp, e.given, .register, 0);
        const cap = switch (reg) {
            .ok => |r| if (r.rep == .registered and r.cap != 0) r.cap else return false,
            .err => return false,
        };
        const s = usys.shmCreate(1);
        if (s.err != .ok) return false;
        const m = usys.shmMap(s.data[0]);
        if (m.err != .ok) return false;
        switch (usys.callTyped(shared.SiteReq, shared.SiteResp, cap, .attach_buf, s.data[0])) {
            .ok => |rep| if (rep != .ok) return false,
            .err => return false,
        }
        e.mine = cap;
        e.buf = @ptrFromInt(m.data[0]);
        return true;
    }

    fn call(e: *End, req: shared.SiteReq) ?shared.SiteResp {
        if (!e.ready()) return null;
        return switch (usys.callTyped(shared.SiteReq, shared.SiteResp, e.mine, req, 0)) {
            .ok => |rep| rep,
            .err => null,
        };
    }
};

var ask: End = .{};
var control: End = .{};

/// The ends this program was given (`sitecheck`, `sitecheck_control`); 0: none.
pub fn setup(ask_cap: u64, control_cap: u64) void {
    ask.given = ask_cap;
    control.given = control_cap;
}

pub const Verdict = enum { clean, listed, unavailable };

/// What `site-check` answers.
pub const Check = struct {
    verdict: Verdict,
    /// The list it is on (`listed`), else "".
    list: []const u8 = "",
    /// That list's category: malware, phishing, scam, threat, other.
    category: []const u8 = "",
    /// How old that list's generation is, in seconds.
    age_s: u64 = 0,
    /// Why there was nothing to ask (`unavailable`): `not-given` (this
    /// program holds no list service), `no-lists-enabled`,
    /// `not-loaded-yet`, `no-answer` (the service did not answer).
    why: []const u8 = "",
    /// Lists asked, of those enabled (`clean`).
    loaded: u64 = 0,
    enabled: u64 = 0,
};

/// One list, as `site-lists` shows it.
pub const List = struct {
    name: []const u8,
    url: []const u8,
    format: shared.SiteFormat,
    category: shared.SiteCategory,
    state: shared.SiteListState,
    enabled: bool,
    custom: bool,
    fetching: bool,
    entries: u64,
    lines: u64,
    skipped: u64,
    /// Unix seconds; 0: never.
    fetched_s: i64,
    checked_s: i64,
    next_s: i64,
    failures: u64,
    /// Fetches finished since the service started, whatever came of
    /// each: an update asked for is done when this has moved.
    fetches: u64,
    last_error: []const u8,
    licence: []const u8,
};

const check_result = mshl.resultShape(mshl.shapeOf(Check), .string);
const lists_shape = mshl.shapeOf([]const List);
const done_result = mshl.resultShape(.nothing, .string);

pub fn signature(name: []const u8) ?mshl.Signature {
    const is = std.mem.eql;
    if (is(u8, name, "site-check")) return .{ .params = &.{.{ .name = "target", .shape = .string }}, .ret = check_result };
    if (is(u8, name, "site-lists")) return .{ .ret = lists_shape };
    if (is(u8, name, "site-list-enable")) return .{ .params = &.{ .{ .name = "name", .shape = .string }, .{ .name = "on", .shape = .bool } }, .ret = done_result };
    if (is(u8, name, "site-list-add")) return .{ .params = &.{.{ .name = "list", .shape = .record }}, .ret = done_result };
    if (is(u8, name, "site-list-remove")) return .{ .params = &.{.{ .name = "name", .shape = .string }}, .ret = done_result };
    if (is(u8, name, "site-lists-update")) return .{ .rest = .string, .ret = done_result };
    return null;
}

fn errWord(code: u64) []const u8 {
    const e = std.enums.fromInt(shared.SiteErr, code) orelse return "error";
    return @tagName(e);
}

fn copyText(it: *mshl.Interp, field: []const u8) ![]const u8 {
    return it.arena.dupe(u8, shared.SiteListStatus.text(field));
}

/// Every list's status, through `e`.
fn readLists(it: *mshl.Interp, e: *End) mshl.Error!?[]List {
    var out: std.ArrayList(List) = .empty;
    var i: u64 = 0;
    while (true) : (i += 1) {
        const rep = e.call(.{ .status = .{ .index = i } }) orelse return null;
        switch (rep) {
            .status => |st| {
                const r = shared.SiteListStatus.decode(e.buf[0..shared.SiteListStatus.size]) orelse return null;
                try out.append(it.arena, .{
                    .name = try copyText(it, &r.name),
                    .url = try copyText(it, &r.url),
                    .format = r.format,
                    .category = r.category,
                    .state = r.state,
                    .enabled = r.enabled,
                    .custom = r.custom,
                    .fetching = r.fetching,
                    .entries = r.entries,
                    .lines = r.lines,
                    .skipped = r.skipped,
                    .fetched_s = r.fetched_s,
                    .checked_s = r.checked_s,
                    .next_s = r.next_s,
                    .failures = r.failures,
                    .fetches = r.fetches,
                    .last_error = try copyText(it, &r.last_error),
                    .licence = try copyText(it, &r.licence),
                });
                if (i + 1 >= st.n) break;
            },
            else => break,
        }
    }
    return out.items;
}

/// A list's index by name, through `e`.
fn indexOf(e: *End, name: []const u8) ?u64 {
    var i: u64 = 0;
    while (true) : (i += 1) {
        const rep = e.call(.{ .status = .{ .index = i } }) orelse return null;
        switch (rep) {
            .status => |st| {
                const r = shared.SiteListStatus.decode(e.buf[0..shared.SiteListStatus.size]) orelse return null;
                if (std.mem.eql(u8, shared.SiteListStatus.text(&r.name), name)) return i;
                if (i + 1 >= st.n) return null;
            },
            else => return null,
        }
    }
}

/// The end a control request goes over: the control end when this
/// program holds it, else the asking end — so the service, not this
/// program, is the one that says `denied`.
fn controlEnd() *End {
    return if (control.given != 0) &control else &ask;
}

fn done(it: *mshl.Interp, rep: ?shared.SiteResp, cmd: []const u8) mshl.Error!Value {
    const r = rep orelse return it.fail("{s}: the list service did not answer", .{cmd});
    return switch (r) {
        .ok => try it.mkResult(true, .nothing),
        .site_err => |x| try it.mkResult(false, .{ .str = errWord(x.code) }),
        else => it.fail("{s}: an unexpected answer", .{cmd}),
    };
}

pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!?Value {
    _ = input;
    const is = std.mem.eql;
    if (is(u8, name, "site-check")) {
        const target = args[0].str;
        if (ask.given == 0) return try it.mkResult(true, try mshl.toValue(it.arena, Check{ .verdict = .unavailable, .why = "not-given" }));
        if (target.len == 0 or target.len > 2048) return try it.mkResult(false, .{ .str = "bad" });
        if (!ask.ready()) return try it.mkResult(true, try mshl.toValue(it.arena, Check{ .verdict = .unavailable, .why = "no-answer" }));
        @memcpy(ask.buf[0..target.len], target);
        const rep = ask.call(.{ .check = .{ .len = target.len } }) orelse return try it.mkResult(true, try mshl.toValue(it.arena, Check{ .verdict = .unavailable, .why = "no-answer" }));
        const c: Check = switch (rep) {
            .clean => |x| .{ .verdict = .clean, .loaded = x.loaded, .enabled = x.enabled },
            .listed => |x| .{
                .verdict = .listed,
                .list = try it.arena.dupe(u8, std.mem.sliceTo(ask.buf[0..32], 0)),
                .category = if (std.enums.fromInt(shared.SiteCategory, @as(u8, @truncate(x.category)))) |k| @tagName(k) else "other",
                .age_s = x.age_s,
            },
            .unavailable => |x| .{ .verdict = .unavailable, .why = switch (std.enums.fromInt(shared.SiteUnavailable, x.why) orelse .not_loaded_yet) {
                .no_lists_enabled => "no-lists-enabled",
                .not_loaded_yet => "not-loaded-yet",
            } },
            .site_err => |x| return try it.mkResult(false, .{ .str = errWord(x.code) }),
            else => return it.fail("site-check: an unexpected answer", .{}),
        };
        return try it.mkResult(true, try mshl.toValue(it.arena, c));
    }
    if (is(u8, name, "site-lists")) {
        const e = if (ask.given != 0) &ask else &control;
        if (e.given == 0) return try mshl.toValue(it.arena, @as([]const List, &.{}));
        const lists = (try readLists(it, e)) orelse return it.fail("site-lists: the list service did not answer", .{});
        return try mshl.toValue(it.arena, @as([]const List, lists));
    }
    if (is(u8, name, "site-list-enable") or is(u8, name, "site-list-remove") or is(u8, name, "site-lists-update")) {
        const e = controlEnd();
        if (e.given == 0) return try it.mkResult(false, .{ .str = "this program holds no list service" });
        var index: u64 = shared.site_all;
        if (args.len > 0) {
            index = indexOf(e, args[0].str) orelse return try it.mkResult(false, .{ .str = "not_found" });
        } else if (!is(u8, name, "site-lists-update")) return it.fail("{s}: a list's name is needed", .{name});
        const req: shared.SiteReq = if (is(u8, name, "site-list-enable"))
            .{ .enable = .{ .index = index, .on = @intFromBool(args[1].asBool()) } }
        else if (is(u8, name, "site-list-remove"))
            .{ .remove = .{ .index = index } }
        else
            .{ .update = .{ .index = index } };
        return try done(it, e.call(req), name);
    }
    if (is(u8, name, "site-list-add")) {
        const e = controlEnd();
        if (e.given == 0) return try it.mkResult(false, .{ .str = "this program holds no list service" });
        if (args[0] != .record) return it.fail("site-list-add: a record {{ name, url, format, category, licence }} is needed", .{});
        const r = args[0].record;
        var d: shared.SiteListDef = .{};
        const field = struct {
            fn put(rec: mshl.Record, k: []const u8, out: []u8) bool {
                const v = rec.get(k) orelse return true;
                if (v != .str or v.str.len > out.len) return false;
                @memcpy(out[0..v.str.len], v.str);
                return true;
            }
            fn word(comptime E: type, rec: mshl.Record, k: []const u8) ?E {
                const v = rec.get(k) orelse return null;
                return if (v == .str) std.meta.stringToEnum(E, v.str) else null;
            }
        };
        if (!field.put(r, "name", &d.name) or !field.put(r, "url", &d.url) or !field.put(r, "licence", &d.licence)) return try it.mkResult(false, .{ .str = "bad" });
        d.format = field.word(shared.SiteFormat, r, "format") orelse return try it.mkResult(false, .{ .str = "bad" });
        d.category = field.word(shared.SiteCategory, r, "category") orelse return try it.mkResult(false, .{ .str = "bad" });
        if (!e.ready()) return it.fail("site-list-add: the list service did not answer", .{});
        d.encode(e.buf[0..shared.SiteListDef.size]);
        return try done(it, e.call(.add), name);
    }
    return null;
}
