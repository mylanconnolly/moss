//! sess — the mshl login command, for a host that holds a `sess` cap
//! (the session manager, usersvc). `login NAME PASS` authenticates the
//! credentials and runs the session to completion, returning `ok { who }`
//! or `err`. It is two steps, and each is a command of its own too:
//! `login-start` (the manager's `login`: the check, and the session
//! opened) and `login-wait` (its `wait`: until the session ends), so a
//! sign-in form can stay up saying "Checking…" through the first and
//! come down before the second. Only data — the name and the
//! passphrase — crosses, and only in the first. This is
//! how a GUI greeter turns credentials collected in a form into a real,
//! authenticated, home-isolated session, instead of a hardcoded check;
//! usersvc unseals the identity, spawns a session domain under the user's
//! budgets with a view of their home, and nobody here sees the key.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mosslib = @import("mosslib");
const acctcmds = @import("acctcmds.zig");
const mshl = mosslib.mshl;
const Value = mshl.Value;

var sess_chan: u64 = 0;
var sess_buf: [*]u8 = undefined;
var attached = false;
/// A terminal to hand the session as its console: with it, `login` opens
/// an interactive session (a shell on that console). Sent once.
var console_cap: u64 = 0;

pub fn setup(sess_cap: u64, console: u64) void {
    sess_chan = sess_cap;
    console_cap = console;
}

/// Whether the host holds a session manager — `login` is offered only then.
pub fn on() bool {
    return sess_chan != 0;
}

pub fn signature(name: []const u8) ?mshl.Signature {
    if (std.mem.eql(u8, name, "enrolled")) return .{ .ret = .bool };
    if (std.mem.eql(u8, name, "enroll")) {
        return .{ .params = &.{ .{ .name = "name", .shape = .string }, .{ .name = "pass", .shape = .string }, .{ .name = "options", .shape = .record, .optional = true } }, .ret = .any };
    }
    if (std.mem.eql(u8, name, "login") or std.mem.eql(u8, name, "login-start")) {
        return .{ .params = &.{ .{ .name = "name", .shape = .string }, .{ .name = "pass", .shape = .string } }, .ret = .any };
    }
    if (std.mem.eql(u8, name, "login-wait")) {
        return .{ .params = &.{.{ .name = "session", .shape = .record }}, .ret = .any };
    }
    return null;
}

/// The page shared with the session manager, for the account commands
/// a session's script has beside these (acctcmds).
pub fn page() ?[*]u8 {
    return if (ensureBuf()) sess_buf else null;
}

/// One shared buffer with usersvc, attached on first use (badge 0 — the
/// unbadged holder of the channel).
fn ensureBuf() bool {
    if (attached) return true;
    const sh = usys.shmCreate(1);
    if (sh.err != .ok) return false;
    const sm = usys.shmMap(sh.data[0]);
    if (sm.err != .ok) return false;
    sess_buf = @ptrFromInt(sm.data[0]);
    switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .attach_buf, sh.data[0])) {
        .ok => {
            attached = true;
            return true;
        },
        .err => return false,
    }
}

fn sessWord(off: usize, s: []const u8) u64 {
    @memcpy(sess_buf[off .. off + s.len], s);
    return @as(u64, off) | (@as(u64, s.len) << 32);
}

fn errResult(it: *mshl.Interp, msg: []const u8) mshl.Error!Value {
    const r = try it.arena.create(mshl.Result);
    r.* = .{ .ok = false, .val = .{ .str = msg } };
    return .{ .result = r };
}

pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value) mshl.Error!?Value {
    // `enrolled`: does this machine have a user at all?
    if (std.mem.eql(u8, name, "enrolled")) {
        return switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .enrolled, 0)) {
            .ok => |r| switch (r) {
                .ok => .{ .bool = true },
                .denied => .{ .bool = false },
                // A refusal is not "nobody": read as that, it had a
                // machine ask for its first user at every boot.
                else => it.fail("enrolled: the session manager refused to say", .{}),
            },
            .err => it.fail("enrolled: the session manager did not answer", .{}),
        };
    }
    // `enroll NAME PASS [OPTIONS]`: make the machine's first user (an
    // administrator), at the login screen; refused once anyone is
    // enrolled. The request is the one `user-add` makes from an
    // administrator's session (acctcmds): the session manager decides
    // by who is asking. OPTIONS: `disk`, what the home may grow to.
    // Its errors are sentences, for the first-boot window to show.
    if (std.mem.eql(u8, name, "enroll")) {
        if (args.len < 2 or args.len > 3 or args[0] != .str or args[1] != .str) return it.fail("{s}: NAME and PASS (strings) expected", .{name});
        const user = args[0].str;
        const pass = args[1].str;
        if (user.len == 0 or user.len > 16 or pass.len == 0 or pass.len > 256) return try errResult(it, "a name is 1 to 16 letters and a passphrase 1 to 256");
        const o = acctcmds.options(if (args.len == 3) args[2] else null) orelse return try errResult(it, "a size is written like 20gb or 500mb, and a home is at least 16mb");
        const disk_kb = o.disk_kb;
        const admin = true;
        if (!ensureBuf()) return it.fail("{s}: cannot attach a buffer to the session manager", .{name});
        const nw = sessWord(0, user);
        const pw = sessWord(512, pass);
        defer @memset(sess_buf[0..1024], 0);
        const rep = switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .{ .add_user = .{ .name = nw, .pass = pw, .policy = shared.userPolicy(admin, disk_kb) } }, 0)) {
            .ok => |r| r,
            .err => return it.fail("{s}: the session manager did not answer", .{name}),
        };
        if (rep != .ok) return try errResult(it, switch (rep) {
            .denied => "this machine already has users",
            .sess_err => |e| switch (e.code) {
                6 => "that name cannot be used (lowercase letters, digits, - and _)",
                10 => "there is a user of that name",
                else => "the account could not be written",
            },
            else => "refused",
        });
        const r = try it.arena.create(mshl.Result);
        r.* = .{ .ok = true, .val = .{ .str = try it.arena.dupe(u8, user) } };
        return .{ .result = r };
    }
    if (std.mem.eql(u8, name, "login-wait")) {
        const bad = "login-wait: the record login-start answered expected";
        if (args.len != 1 or args[0] != .record) return it.fail(bad, .{});
        const who = args[0].record.get("who") orelse return it.fail(bad, .{});
        const sid = args[0].record.get("session") orelse return it.fail(bad, .{});
        if (who != .str or sid != .int or sid.int < 0) return it.fail(bad, .{});
        return try waitFor(it, @intCast(sid.int), who.str, true);
    }
    const start = std.mem.eql(u8, name, "login-start");
    if (!start and !std.mem.eql(u8, name, "login")) return null;
    if (args.len != 2 or args[0] != .str or args[1] != .str) return it.fail("{s}: NAME and PASS (strings) expected", .{name});
    const user = args[0].str;
    const pass = args[1].str;
    // What was typed is answered, never a stop: a name or a passphrase
    // of a length no account has is refused as a wrong one is, so a
    // login screen shows it and asks again. Until 2026-12-12 this
    // stopped the line, and the Pi's sign-in screen with it, for an
    // Enter pressed in the name field with the passphrase still empty.
    if (user.len == 0 or user.len > 16 or pass.len == 0 or pass.len > 256) {
        return try errResult(it, "denied");
    }
    if (!ensureBuf()) return it.fail("{s}: cannot attach a buffer to the session manager", .{name});

    const nw = sessWord(0, user);
    const pw = sessWord(512, pass);
    defer @memset(sess_buf[0..1024], 0); // the passphrase leaves this buffer wiped

    const console = console_cap;
    console_cap = 0; // sent once — it becomes the session's
    const rep = switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .{ .login = .{ .name = nw, .pass = pw } }, console)) {
        .ok => |r| r,
        .err => return it.fail("{s}: the session manager did not answer", .{name}),
    };
    const sid = switch (rep) {
        .session => |s| s.sid,
        .denied => return try errResult(it, "denied"),
        else => return try errResult(it, "refused"),
    };
    if (!start) return try waitFor(it, sid, user, false);

    // `login-start`: the session is open and running. The caller waits
    // for it with `login-wait`, handed this record.
    const keys = try it.arena.alloc([]const u8, 2);
    keys[0] = "who";
    keys[1] = "session";
    const vals = try it.arena.alloc(Value, 2);
    vals[0] = .{ .str = try it.arena.dupe(u8, user) };
    vals[1] = .{ .int = @intCast(sid) };
    const r = try it.arena.create(mshl.Result);
    r.* = .{ .ok = true, .val = .{ .record = .{ .keys = keys, .vals = vals } } };
    return .{ .result = r };
}

/// Run session `sid` to completion (the manager tears it down when it
/// ends) and answer `ok { who }`. The console-less session is the
/// verifier program: it does its home I/O and exits. `strict`
/// (`login-wait`): a session the manager does not know (ended and torn
/// down, or never opened) is `err gone`, one another caller already
/// waits on `err busy`, and no answer stops the line; `login` has
/// always answered `ok` once the session was open, and still does.
fn waitFor(it: *mshl.Interp, sid: u64, user: []const u8, strict: bool) mshl.Error!Value {
    const rep = usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .{ .wait = .{ .sid = sid } }, 0);
    if (strict) switch (rep) {
        .ok => |r| switch (r) {
            .exited => {},
            .sess_err => |e| return try errResult(it, if (e.code == 3) "busy" else "gone"),
            else => return try errResult(it, "gone"),
        },
        .err => return it.fail("login-wait: the session manager did not answer", .{}),
    };

    const keys = try it.arena.alloc([]const u8, 1);
    keys[0] = "who";
    const vals = try it.arena.alloc(Value, 1);
    vals[0] = .{ .str = try it.arena.dupe(u8, user) };
    const r = try it.arena.create(mshl.Result);
    r.* = .{ .ok = true, .val = .{ .record = .{ .keys = keys, .vals = vals } } };
    return .{ .result = r };
}
