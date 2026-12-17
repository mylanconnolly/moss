//! The session's keyboard commands, a thin client of the seat keyboard
//! service's control endpoint (`keyboard_control`, `KeyCtlReq`): which
//! layouts the session types with and in what order, repeat, the Compose
//! key and the accessibility filters (`sessionkeyboard`, the user's
//! conf/keyboard.msh pushed at sign-in and reverted at logout, as
//! `sessionlocale` is for the locale); every layout there is
//! (`keyboard-layouts`); what types now (`keyboard-state`, the top bar's
//! indicator); and choosing one (`keyboard-select`, its menu).
//!
//! The settings record is read here, in the script's domain, and told to
//! keysvc field by field: keysvc parses the system's layer only, from the
//! archive, before anyone signs in.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const Value = mshl.Value;

var chan: u64 = 0;

pub fn setup(control: u64) void {
    chan = control;
}

pub fn on() bool {
    return chan != 0;
}

fn ask(req: shared.KeyCtlReq) ?shared.KeyResp {
    return switch (usys.callTyped(shared.KeyCtlReq, shared.KeyResp, chan, req, 0)) {
        .ok => |r| r,
        .err => null,
    };
}

fn wordStr(it: *mshl.Interp, words: []const u64) mshl.Error![]const u8 {
    var b: [24]u8 = undefined;
    var n: usize = 0;
    for (words) |w| {
        const bytes: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, w));
        for (bytes) |c| {
            if (c == 0) return it.arena.dupe(u8, b[0..n]);
            b[n] = c;
            n += 1;
        }
    }
    return it.arena.dupe(u8, b[0..n]);
}

const Layout = struct { name: []const u8, label: []const u8 };

fn layoutAt(it: *mshl.Interp, available: bool, i: usize) mshl.Error!?Layout {
    const rep = ask(if (available) .{ .available_at = .{ .index = i } } else .{ .layout_at = .{ .index = i } }) orelse return null;
    return switch (rep) {
        .layout => |l| .{ .name = try wordStr(it, &.{ l.a, l.b }), .label = try wordStr(it, &.{l.label}) },
        else => null,
    };
}

fn all(it: *mshl.Interp, available: bool) mshl.Error![]Layout {
    var list: std.ArrayList(Layout) = .empty;
    var i: usize = 0;
    while (i < 256) : (i += 1) {
        const l = try layoutAt(it, available, i) orelse break;
        try list.append(it.arena, l);
    }
    return list.items;
}

/// Sticky keys' modifiers, as words: "shift ctrl".
fn modNames(it: *mshl.Interp, bits: u8) mshl.Error![]const u8 {
    const names = [_][]const u8{ "shift", "ctrl", "alt", "meta", "level3" };
    var out: std.ArrayList(u8) = .empty;
    for (names, 0..) |n, i| if (bits & (@as(u8, 1) << @intCast(i)) != 0) {
        if (out.items.len > 0) try out.append(it.arena, ' ');
        try out.appendSlice(it.arena, n);
    };
    return out.items;
}

const State = struct {
    layouts: []const []const u8,
    labels: []const []const u8,
    active: i64,
    label: []const u8,
    sticky: bool,
    slow: bool,
    bounce: bool,
    repeat: bool,
    latched: []const u8,
    locked: []const u8,
};

pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value, _: ?Value) mshl.Error!?Value {
    if (!on()) return null;
    if (std.mem.eql(u8, name, "keyboard-layouts")) {
        return try mshl.toValue(it.arena, try all(it, true));
    }
    if (std.mem.eql(u8, name, "keyboard-state")) {
        const rep = ask(.state) orelse return it.fail("keyboard-state: the keyboard service did not answer", .{});
        const st = switch (rep) {
            .state => |s| s,
            else => return it.fail("keyboard-state: the keyboard service did not say", .{}),
        };
        const mine = try all(it, false);
        const names = try it.arena.alloc([]const u8, mine.len);
        const labels = try it.arena.alloc([]const u8, mine.len);
        for (mine, 0..) |l, i| {
            names[i] = l.name;
            labels[i] = l.label;
        }
        const flags = st.word >> 16 & 0xffff;
        return try mshl.toValue(it.arena, State{
            .layouts = names,
            .labels = labels,
            .active = @intCast(st.word & 0xff),
            .label = try wordStr(it, &.{st.label}),
            .sticky = flags & shared.key_flag_sticky != 0,
            .slow = flags & shared.key_flag_slow != 0,
            .bounce = flags & shared.key_flag_bounce != 0,
            .repeat = flags & shared.key_flag_repeat_off == 0,
            .latched = try modNames(it, @truncate(st.word >> 32)),
            .locked = try modNames(it, @truncate(st.word >> 40)),
        });
    }
    if (std.mem.eql(u8, name, "keyboard-select")) {
        // By its xkb name, or its place in the session's list.
        var index: ?usize = null;
        if (args[0] == .int) {
            if (args[0].int >= 0) index = @intCast(args[0].int);
        } else {
            for (try all(it, false), 0..) |l, i| {
                if (std.mem.eql(u8, l.name, args[0].str)) index = i;
            }
        }
        const i = index orelse return .{ .bool = false };
        const rep = ask(.{ .select = .{ .index = i } }) orelse return it.fail("keyboard-select: the keyboard service did not answer", .{});
        return .{ .bool = rep == .ok };
    }
    if (std.mem.eql(u8, name, "sessionkeyboard")) {
        if (args.len == 0) {
            const rep = ask(.revert) orelse return it.fail("sessionkeyboard: the keyboard service did not answer", .{});
            return try it.mkResult(rep == .ok, .{ .str = "system" });
        }
        const text = args[0].str;
        const v = it.parseData(text) catch return try it.mkResult(false, .{ .str = "not_data" });
        if (v != .record) return try it.mkResult(false, .{ .str = "not_a_record" });
        const r = v.record;
        var said: std.ArrayList(u8) = .empty;
        if (r.get("layouts")) |l| if (l == .list) {
            const avail = try all(it, true);
            var packed_list: u64 = std.math.maxInt(u64);
            var n: usize = 0;
            for (l.list) |item| {
                if (item != .str or n == 8) continue;
                for (avail, 0..) |a, i| if (std.mem.eql(u8, a.name, item.str)) {
                    packed_list &= ~(@as(u64, 0xff) << @intCast(n * 8));
                    packed_list |= @as(u64, i) << @intCast(n * 8);
                    n += 1;
                    if (said.items.len > 0) try said.append(it.arena, ' ');
                    try said.appendSlice(it.arena, item.str);
                    break;
                };
            }
            if (n == 0) return try it.mkResult(false, .{ .str = "no_layout" });
            const rep = ask(.{ .set_layouts = .{ .list = packed_list } }) orelse return it.fail("sessionkeyboard: the keyboard service did not answer", .{});
            if (rep != .ok) return try it.mkResult(false, .{ .str = "refused" });
            // The first of a list types (keysvc keeps the one typing
            // when it is still in the list, for a list it changes by
            // itself; a list told by the session's settings is an order).
            _ = ask(.{ .select = .{ .index = 0 } });
        };
        const delay = r.get("repeat_delay");
        const interval = r.get("repeat_interval");
        const rep_on = r.get("repeat");
        if (delay != null or interval != null or rep_on != null) {
            _ = ask(.{ .set_repeat = .{
                .delay = if (delay) |d| (if (d == .int and d.int > 0) @intCast(d.int) else 400) else 400,
                .interval = if (interval) |d| (if (d == .int and d.int > 0) @intCast(d.int) else 33) else 33,
                .on = if (rep_on) |x| @intFromBool(x.asBool()) else 1,
            } });
        }
        if (r.get("compose")) |c| if (c == .str) {
            const code: u64 = if (std.mem.eql(u8, c.str, "rmeta")) 126 else if (std.mem.eql(u8, c.str, "menu")) 127 else if (std.mem.eql(u8, c.str, "caps")) 58 else 0;
            _ = ask(.{ .set_compose = .{ .code = code } });
        };
        const sticky = r.get("sticky_keys");
        const slow = r.get("slow_keys");
        const bounce = r.get("bounce_keys");
        if (sticky != null or slow != null or bounce != null) {
            _ = ask(.{ .set_filters = .{
                .sticky = if (sticky) |x| @intFromBool(x.asBool()) else 0,
                .slow = if (slow) |x| (if (x == .int and x.int > 0) @intCast(x.int) else 0) else 0,
                .bounce = if (bounce) |x| (if (x == .int and x.int > 0) @intCast(x.int) else 0) else 0,
            } });
        }
        return try it.mkResult(true, .{ .str = said.items });
    }
    return null;
}

const result = mshl.resultShape(.string, .string);

pub fn signature(name: []const u8) ?mshl.Signature {
    if (std.mem.eql(u8, name, "keyboard-layouts")) return .{ .ret = comptime mshl.shapeOf([]const Layout) };
    if (std.mem.eql(u8, name, "keyboard-state")) return .{ .ret = comptime mshl.shapeOf(State) };
    if (std.mem.eql(u8, name, "keyboard-select")) return .{ .params = &.{.{ .name = "layout", .shape = .any }}, .ret = .bool };
    if (std.mem.eql(u8, name, "sessionkeyboard")) return .{ .params = &.{.{ .name = "settings", .shape = .string, .optional = true }}, .ret = result };
    return null;
}
