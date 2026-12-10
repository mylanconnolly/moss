//! sess — the mshl login command, for a host that holds a `sess` cap
//! (the session manager, usersvc). `login NAME PASS` authenticates the
//! credentials and runs the session to completion, returning `ok { who }`
//! or `err`. Only data — the name and the passphrase — crosses. This is
//! how a GUI greeter turns credentials collected in a form into a real,
//! authenticated, home-isolated session, instead of a hardcoded check;
//! usersvc unseals the identity, spawns a session domain under the user's
//! budgets with a view of their home, and nobody here sees the key.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mosslib = @import("mosslib");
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
    if (std.mem.eql(u8, name, "enroll") or std.mem.eql(u8, name, "user-add")) {
        return .{ .params = &.{ .{ .name = "name", .shape = .string }, .{ .name = "pass", .shape = .string }, .{ .name = "options", .shape = .record, .optional = true } }, .ret = .any };
    }
    if (std.mem.eql(u8, name, "user-limit")) {
        return .{ .params = &.{ .{ .name = "name", .shape = .string }, .{ .name = "size", .shape = .{ .one_of = &.{ .int, .string } } } }, .ret = .any };
    }
    if (std.mem.eql(u8, name, "login")) {
        return .{ .params = &.{ .{ .name = "name", .shape = .string }, .{ .name = "pass", .shape = .string } }, .ret = .any };
    }
    return null;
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
    // enrolled. `user-add NAME PASS [OPTIONS]`: make another, from an
    // administrator's session. One request to the session manager
    // (`add_user`), which decides by who is asking; the two names are
    // for the two places it is asked from. OPTIONS: `disk`, what the
    // home may grow to (bytes, or text such as "20gb"; none, and it
    // has the volume's free space), and `admin`.
    if (std.mem.eql(u8, name, "enroll") or std.mem.eql(u8, name, "user-add")) {
        if (args.len < 2 or args.len > 3 or args[0] != .str or args[1] != .str) return it.fail("{s}: NAME and PASS (strings) expected", .{name});
        const user = args[0].str;
        const pass = args[1].str;
        if (user.len == 0 or user.len > 16 or pass.len == 0 or pass.len > 256) return try errResult(it, "a name is 1 to 16 letters and a passphrase 1 to 256");
        var disk_kb: u64 = 0;
        var admin = false;
        if (args.len == 3) {
            if (args[2] != .record) return it.fail("{s}: OPTIONS is a record, such as {{ disk: 20gb }}", .{name});
            if (args[2].record.get("disk")) |d| switch (d) {
                .int => |n| disk_kb = @intCast(@max(n, 0) >> 10),
                .str => |t| disk_kb = shared.sizes.parseKb(t) orelse return try errResult(it, "a size is written like 20gb or 500mb"),
                else => return try errResult(it, "a size is written like 20gb or 500mb"),
            };
            if (args[2].record.get("admin")) |ad| admin = ad == .bool and ad.bool;
        }
        // Below this a home could not hold its own settings.
        if (disk_kb != 0 and disk_kb < 16 << 10) return try errResult(it, "a home is at least 16mb");
        if (!ensureBuf()) return it.fail("{s}: cannot attach a buffer to the session manager", .{name});
        const nw = sessWord(0, user);
        const pw = sessWord(512, pass);
        defer @memset(sess_buf[0..1024], 0);
        const rep = switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .{ .add_user = .{ .name = nw, .pass = pw, .policy = shared.userPolicy(admin, disk_kb) } }, 0)) {
            .ok => |r| r,
            .err => return it.fail("{s}: the session manager did not answer", .{name}),
        };
        if (rep != .ok) return try errResult(it, switch (rep) {
            .denied => if (name[0] == 'e') "this machine already has users" else "only an administrator makes users",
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
    // `user-limit NAME SIZE`: what a user's home may grow to, from an
    // administrator's session (`set_disk`).
    if (std.mem.eql(u8, name, "user-limit")) {
        if (args.len != 2 or args[0] != .str) return it.fail("user-limit: NAME and SIZE expected", .{});
        const kb: u64 = switch (args[1]) {
            .int => |n| @intCast(@max(n, 0) >> 10),
            .str => |t| shared.sizes.parseKb(t) orelse return try errResult(it, "a size is written like 20gb or 500mb, or none"),
            else => return try errResult(it, "a size is written like 20gb or 500mb, or none"),
        };
        if (kb != 0 and kb < 16 << 10) return try errResult(it, "a home is at least 16mb");
        if (args[0].str.len == 0 or args[0].str.len > 16) return try errResult(it, "there is no such user");
        if (!ensureBuf()) return it.fail("user-limit: cannot attach a buffer to the session manager", .{});
        const rep = switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .{ .set_disk = .{ .name = sessWord(0, args[0].str), .kb = kb } }, 0)) {
            .ok => |r| r,
            .err => return it.fail("user-limit: the session manager did not answer", .{}),
        };
        if (rep != .ok) return try errResult(it, switch (rep) {
            .denied => "only an administrator sets a limit",
            .sess_err => |e| switch (e.code) {
                2 => "there is no such user",
                9 => "that home is on another machine, and its limit is set there",
                else => "the account could not be written",
            },
            else => "refused",
        });
        const r = try it.arena.create(mshl.Result);
        r.* = .{ .ok = true, .val = .{ .str = try it.arena.dupe(u8, args[0].str) } };
        return .{ .result = r };
    }
    if (!std.mem.eql(u8, name, "login")) return null;
    if (args.len != 2 or args[0] != .str or args[1] != .str) return it.fail("login: NAME and PASS (strings) expected", .{});
    const user = args[0].str;
    const pass = args[1].str;
    if (user.len == 0 or user.len > 16 or pass.len == 0 or pass.len > 256) {
        return it.fail("login: a name is 1..16 bytes and a passphrase 1..256", .{});
    }
    if (!ensureBuf()) return it.fail("login: cannot attach a buffer to the session manager", .{});

    const nw = sessWord(0, user);
    const pw = sessWord(512, pass);
    defer @memset(sess_buf[0..1024], 0); // the passphrase leaves this buffer wiped

    const console = console_cap;
    console_cap = 0; // sent once — it becomes the session's
    const rep = switch (usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .{ .login = .{ .name = nw, .pass = pw } }, console)) {
        .ok => |r| r,
        .err => return it.fail("login: the session manager did not answer", .{}),
    };
    const sid = switch (rep) {
        .session => |s| s.sid,
        .denied => return try errResult(it, "denied"),
        else => return try errResult(it, "refused"),
    };
    // Run the session to completion and tear it down. The console-less
    // session is the verifier program: it does its home I/O and exits.
    _ = usys.callTyped(shared.SessReq, shared.SessResp, sess_chan, .{ .wait = .{ .sid = sid } }, 0);

    const keys = try it.arena.alloc([]const u8, 1);
    keys[0] = "who";
    const vals = try it.arena.alloc(Value, 1);
    vals[0] = .{ .str = try it.arena.dupe(u8, user) };
    const r = try it.arena.create(mshl.Result);
    r.* = .{ .ok = true, .val = .{ .record = .{ .keys = keys, .vals = vals } } };
    return .{ .result = r };
}
