//! acct: the commands that keep a machine's users, for a program that
//! holds a session's channel to the session manager (`sess`): `user-list`,
//! `user-add`, `user-limit`, `user-admin`, `user-remove`, `passwd`.
//!
//! One implementation for the shell in a terminal and for a window's
//! script (the Users application). Each is a request to the session
//! manager, which decides by who is asking: an administrator's session
//! may do all of it, anyone else may list themselves and change their
//! own passphrase. Nothing is decided here.
//!
//! An answer is `ok`, or `err` with one word a script can match:
//!
//!   denied          not an administrator (or the passphrase was wrong)
//!   not_found       no such user
//!   exists          there is a user of that name
//!   bad_name        a name is lowercase letters, digits, - and _
//!   signed_in       they are signed in; a user is removed when not
//!   last_admin      a machine keeps one administrator
//!   yourself        a user does not remove themselves
//!   home_elsewhere  the home is on another machine, and is kept there
//!   no_session      this program has no session manager to ask
//!   refused         the record could not be written, or anything else

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const Value = mshl.Value;

var chan: u64 = 0;
/// The page shared with the session manager, when the holder has one
/// attached already (the shell) or attaches on first use (a script).
var buffer: ?*const fn () ?[*]u8 = null;

pub fn setup(sess_chan: u64, buf: *const fn () ?[*]u8) void {
    chan = sess_chan;
    buffer = buf;
}

pub fn on() bool {
    return chan != 0;
}

pub const command_names = [_][]const u8{ "user-list", "user-add", "user-limit", "user-admin", "user-remove", "passwd" };

const err_word: mshl.Shape = .{ .one_of = &.{ .{ .word = "denied" }, .{ .word = "not_found" }, .{ .word = "exists" }, .{ .word = "bad_name" }, .{ .word = "signed_in" }, .{ .word = "last_admin" }, .{ .word = "yourself" }, .{ .word = "home_elsewhere" }, .{ .word = "no_session" }, .{ .word = "refused" } } };
const done = mshl.resultShape(.nothing, err_word);
const name_param: mshl.Param = .{ .name = "name", .shape = .string };
const size_shape: mshl.Shape = .{ .one_of = &.{ .int, .string } };

/// One user, as `user-list` lists them. `disk` is bytes, 0 for no limit.
pub const User = struct { name: []const u8, admin: bool, disk: i64, open: bool, you: bool };
const users_shape = mshl.shapeOf([]const User);

pub fn signature(name: []const u8) ?mshl.Signature {
    const is = std.mem.eql;
    if (is(u8, name, "user-list")) return .{ .ret = users_shape };
    if (is(u8, name, "user-add")) return .{ .params = &.{ name_param, .{ .name = "pass", .shape = .string }, .{ .name = "options", .shape = .record, .optional = true } }, .ret = done };
    if (is(u8, name, "user-limit")) return .{ .params = &.{ name_param, .{ .name = "size", .shape = size_shape } }, .ret = done };
    if (is(u8, name, "user-admin")) return .{ .params = &.{ name_param, .{ .name = "on", .shape = .bool } }, .ret = done };
    if (is(u8, name, "user-remove")) return .{ .params = &.{name_param}, .ret = done };
    if (is(u8, name, "passwd")) return .{ .params = &.{ .{ .name = "old", .shape = .string }, .{ .name = "new", .shape = .string } }, .ret = done };
    return null;
}

/// What a person may say of a new user: `{ disk: 20gb, admin: true }`,
/// the size as bytes or as text they typed. Null with a line stopped
/// is the caller's to raise; null here is "not a size".
pub const Options = struct { disk_kb: u64 = 0, admin: bool = false };
pub fn options(v: ?Value) ?Options {
    var o: Options = .{};
    const rec = (v orelse return o);
    if (rec != .record) return null;
    if (rec.record.get("disk")) |d| o.disk_kb = sizeKb(d) orelse return null;
    if (rec.record.get("admin")) |ad| o.admin = ad == .bool and ad.bool;
    return o;
}

/// A size as bytes or as typed text, in KB; null when it is neither,
/// or is a limit under the 16 MB a home needs to hold its own settings.
pub fn sizeKb(v: Value) ?u64 {
    const kb: u64 = switch (v) {
        .int => |n| @intCast(@max(n, 0) >> 10),
        .str => |t| shared.sizes.parseKb(t) orelse return null,
        else => return null,
    };
    if (kb != 0 and kb < 16 << 10) return null;
    return kb;
}

fn word(off: usize, buf: [*]u8, s: []const u8) u64 {
    @memcpy(buf[off .. off + s.len], s);
    return @as(u64, off) | (@as(u64, s.len) << 32);
}

fn errOf(rep: shared.SessResp) []const u8 {
    return switch (rep) {
        .denied => "denied",
        .sess_err => |e| switch (e.code) {
            2 => "not_found",
            5 => "denied",
            6 => "bad_name",
            9 => "home_elsewhere",
            10 => "exists",
            11 => "signed_in",
            12 => "last_admin",
            13 => "yourself",
            else => "refused",
        },
        else => "refused",
    };
}

/// Ask, and answer `ok` or `err WORD`.
fn ask(it: *mshl.Interp, req: shared.SessReq) mshl.Error!Value {
    return switch (usys.callTyped(shared.SessReq, shared.SessResp, chan, req, 0)) {
        .ok => |rep| if (rep == .ok) try it.mkResult(true, .nothing) else try it.mkResult(false, .{ .str = errOf(rep) }),
        .err => try it.mkResult(false, .{ .str = "refused" }),
    };
}

/// null = not one of these.
pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value) mshl.Error!?Value {
    const is = std.mem.eql;
    if (signature(name) == null) return null;
    if (chan == 0) return if (is(u8, name, "user-list")) it.fail("user-list: no session manager here", .{}) else try it.mkResult(false, .{ .str = "no_session" });
    const buf = (buffer orelse return try it.mkResult(false, .{ .str = "no_session" }))() orelse return it.fail("{s}: cannot share a page with the session manager", .{name});

    if (is(u8, name, "user-list")) {
        const len: usize = switch (usys.callTyped(shared.SessReq, shared.SessResp, chan, .users, 0)) {
            .ok => |rep| switch (rep) {
                .data => |d| @intCast(@min(d.len, 4096)),
                else => return it.fail("user-list: {s}", .{errOf(rep)}),
            },
            .err => |e| return it.fail("user-list: {t}", .{e}),
        };
        const v = try mshl.tableize(it.arena, try it.parseData(try it.arena.dupe(u8, buf[0..len])));
        if (v == .list and v.list.len == 0) return .{ .table = .{ .cols = &.{ "name", "admin", "disk", "open", "you" }, .rows = &.{} } };
        return v;
    }
    const user = args[0].str;
    if (is(u8, name, "passwd")) {
        const old = args[0].str;
        const new = args[1].str;
        // What was typed is answered, not a stop (an empty current
        // passphrase in the Users app's form stopped its script, and
        // its window went with it, until 2026-12-12):
        // no passphrase has another length, so an `old` of one is a
        // wrong one, and a `new` of one cannot be made.
        if (old.len == 0 or old.len > 256) return try it.mkResult(false, .{ .str = "denied" });
        if (new.len == 0 or new.len > 256) return try it.mkResult(false, .{ .str = "refused" });
        defer @memset(buf[0..1024], 0);
        return try ask(it, .{ .passwd = .{ .old = word(0, buf, old), .new = word(512, buf, new) } });
    }
    if (user.len == 0 or user.len > 16) return try it.mkResult(false, .{ .str = "bad_name" });
    if (is(u8, name, "user-add")) {
        const pass = args[1].str;
        if (pass.len == 0 or pass.len > 256) return it.fail("user-add: a passphrase is 1 to 256 bytes", .{});
        const o = options(if (args.len > 2) args[2] else null) orelse return it.fail("user-add: a size is written like 20gb or 500mb, and a home is at least 16mb", .{});
        defer @memset(buf[0..1024], 0);
        return try ask(it, .{ .add_user = .{ .name = word(0, buf, user), .pass = word(512, buf, pass), .policy = shared.userPolicy(o.admin, o.disk_kb) } });
    }
    if (is(u8, name, "user-limit")) {
        const kb = sizeKb(args[1]) orelse return it.fail("user-limit: a size is written like 20gb or 500mb, or none, and a home is at least 16mb", .{});
        return try ask(it, .{ .set_disk = .{ .name = word(0, buf, user), .kb = kb } });
    }
    if (is(u8, name, "user-admin")) return try ask(it, .{ .set_admin = .{ .name = word(0, buf, user), .on = @intFromBool(args[1].bool) } });
    if (is(u8, name, "user-remove")) return try ask(it, .{ .remove_user = .{ .name = word(0, buf, user) } });
    return null;
}
