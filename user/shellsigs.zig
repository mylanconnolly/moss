//! The signatures of the commands that are the shell's own: the ones
//! it answers itself (`help`, `ps`, `run`, `share`, ...), beside the
//! families it takes from elsewhere (files, the network, the system).
//! In a file of their own, and pure, so that a host tool can read them:
//! the command reference (docs/commands/) has its synopses checked
//! against exactly these (tools/cmdref.zig).

const std = @import("std");
const shared = @import("shared");
const mshl = @import("mosslib").mshl;

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Shape = mshl.Shape;
const Param = mshl.Param;
const svc_result = mshl.resultShape(.{ .one_of = &.{ .{ .word = "started" }, .{ .word = "stopped" } } }, .{ .one_of = &.{ .{ .word = "refused" }, .{ .word = "unreachable" } } });
const run_err: Shape = .{ .one_of = &.{ .{ .word = "not_found" }, .{ .word = "unreadable" }, .{ .word = "bad_digest" }, .{ .word = "bad_manifest" }, .{ .word = "no_such_path" }, .{ .word = "refused" } } };
const run_result = mshl.resultShape(.any, run_err);
const install_result = mshl.resultShape(.nothing, .{ .one_of = &.{ .{ .word = "not_found" }, .{ .word = "unreadable" }, .{ .word = "bad_digest" }, .{ .word = "bad_manifest" }, .{ .word = "no_store" }, mshl.shapeOf(shared.FsErr) } });
const sess_err: Shape = .{ .one_of = &.{ .{ .word = "not_found" }, .{ .word = "denied" }, .{ .word = "no_such_user" }, .{ .word = "exists" }, .{ .word = "no_session" }, .{ .word = "refused" }, .{ .word = "no_room" }, .{ .word = "home_elsewhere" }, .{ .word = "bad_name" } } };
const sess_result = mshl.resultShape(.nothing, sess_err);
const rspawn_result = mshl.resultShape(mshl.shapeOf(struct { node: i64, rpc_40_plus_2: i64 }), .{ .one_of = &.{ mshl.shapeOf(shared.FabErr), .{ .word = "error" } } });
pub const Proc = struct { id: i64, name: []const u8, state: enum { alive, dying, dead }, threads: i64, kobj_kb: i64, kobj_max: i64, user_kb: i64, user_max: i64 };
pub const Mem = struct { free_mb: i64, total_mb: i64, cores: i64, uptime_s: i64 };
pub const Svc = struct { name: []const u8, state: enum { up, down }, restarts: i64, max: i64 };
pub const Node = struct { id: i64, state: enum { up, down }, free_mb: i64 };
const limits_shape: Shape = .{ .record_of = &.{ .{ .key = "loop_turns", .shape = .{ .one_of = &.{ .int, .nothing } } }, .{ .key = "list_items", .shape = .int } } };
const ps_shape = mshl.shapeOf([]const Proc);
const mem_shape = mshl.shapeOf(Mem);
const svc_shape = mshl.shapeOf([]const Svc);
const nodes_shape = mshl.shapeOf([]const Node);

/// The names, for whoever lists them.
pub const command_names = [_][]const u8{ "help", "exit", "clear", "ps", "mem", "svc", "start", "stop", "nodes", "rspawn", "rand", "run", "install", "share", "unshare", "shares", "accept-share", "passwd", "user-add", "user-limit", "limits" };

pub fn signature(name: []const u8) ?mshl.Signature {
    if (is(name, "help")) return .{ .params = &.{.{ .name = "topic", .shape = .string, .optional = true }}, .ret = .string };
    if (is(name, "exit") or is(name, "clear")) return .{ .ret = .nothing };
    if (is(name, "limits")) return .{ .params = &.{.{ .name = "change", .shape = .record, .optional = true }}, .ret = limits_shape };
    if (is(name, "ps")) return .{ .ret = ps_shape };
    if (is(name, "mem")) return .{ .ret = mem_shape };
    if (is(name, "svc")) return .{ .ret = svc_shape };
    if (is(name, "start") or is(name, "stop")) return .{ .params = &.{.{ .name = "service", .shape = .string }}, .ret = svc_result };
    if (is(name, "nodes")) return .{ .ret = nodes_shape };
    if (is(name, "rspawn")) return .{ .params = &.{ .{ .name = "node", .shape = .int }, .{ .name = "image", .shape = .int } }, .ret = rspawn_result };
    if (is(name, "rand")) return .{ .ret = .string };
    if (is(name, "run")) return .{ .params = &.{ .{ .name = "program", .shape = .string }, .{ .name = "path", .shape = .string, .optional = true } }, .ret = run_result };
    if (is(name, "install")) return .{ .params = &.{.{ .name = "program", .shape = .string }}, .ret = install_result };
    if (is(name, "share")) return .{ .params = &.{ .{ .name = "path", .shape = .string }, .{ .name = "name", .shape = .string }, .{ .name = "user", .shape = .string }, .{ .name = "mode", .shape = .{ .word = "rw" }, .optional = true } }, .ret = sess_result };
    if (is(name, "unshare") or is(name, "accept-share")) return .{ .params = &.{.{ .name = "name", .shape = .string }}, .ret = sess_result };
    if (is(name, "shares")) return .{ .ret = .table };
    if (is(name, "user-limit")) return .{ .params = &.{ .{ .name = "name", .shape = .string }, .{ .name = "size", .shape = .{ .one_of = &.{ .int, .string } } } }, .ret = sess_result };
    if (is(name, "user-add")) return .{ .params = &.{ .{ .name = "name", .shape = .string }, .{ .name = "pass", .shape = .string }, .{ .name = "options", .shape = .record, .optional = true } }, .ret = sess_result };
    if (is(name, "passwd")) return .{ .params = &.{ .{ .name = "old", .shape = .string }, .{ .name = "new", .shape = .string } }, .ret = sess_result };
    return null;
}
