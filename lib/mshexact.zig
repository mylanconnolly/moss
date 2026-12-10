//! The commands that make an exact number and take one apart: `exact`,
//! `exact-write`, `exact-pow` and the functions `exact-sqrt` ...
//! `exact-abs`. The value and its operators are the language's
//! (`Value.exact` in mshl.zig); arithmetic is lib/calc.zig's. Pure
//! computation: it asks nothing of anything, so every host that runs a
//! script registers these (user/calccmds.zig), and the language's own
//! tests and documentation examples run them too.
//!
//! Every name begins `exact-` but the first. The functions keep the
//! calculator's names after it, so `exact-sqrt` is `sqrt` in a
//! calculator's sum. A bare `sqrt` or `sin` would read as the float
//! function every other language has, `log` is already the command that
//! writes to the system log, and `abs` and `exp` are words a script
//! may well want for its own: one prefix for all of them says what
//! they answer and keeps them out of everyone's way.

const std = @import("std");
const mshl = @import("mshl.zig");
const calc = @import("calc.zig");
const Value = mshl.Value;
const Shape = mshl.Shape;

const funcs = [_]struct { name: []const u8, f: calc.Func }{
    .{ .name = "exact-sqrt", .f = .sqrt }, .{ .name = "exact-exp", .f = .exp },   .{ .name = "exact-ln", .f = .ln },
    .{ .name = "exact-log", .f = .log },   .{ .name = "exact-sin", .f = .sin },   .{ .name = "exact-cos", .f = .cos },
    .{ .name = "exact-tan", .f = .tan },   .{ .name = "exact-asin", .f = .asin }, .{ .name = "exact-acos", .f = .acos },
    .{ .name = "exact-atan", .f = .atan }, .{ .name = "exact-abs", .f = .abs },
};

pub const command_names = [_][]const u8{ "exact", "exact-write", "exact-pow" } ++ blk: {
    var names: [funcs.len][]const u8 = undefined;
    for (funcs, 0..) |f, i| names[i] = f.name;
    break :blk names;
};

/// What `exact-write` answers: `calc`'s answer, field for field.
pub const Written = struct { text: []const u8, whole: bool, fraction: []const u8, approx: bool, exact: []const u8 };
const written_shape = mshl.shapeOf(Written);

/// What an exact number is made from: one already, an int, or text in
/// the calculator's syntax. (A float is refused by the command itself,
/// saying why, rather than by the shape.)
const operand: Shape = .{ .one_of = &.{ .exact, .int, .string, .float } };

pub fn signature(name: []const u8) ?mshl.Signature {
    const one: mshl.Signature = .{ .params = &.{.{ .name = "value", .shape = operand, .optional = true }}, .input = .{ .optional = operand }, .ret = .exact };
    if (std.mem.eql(u8, name, "exact")) return one;
    for (funcs) |f| if (std.mem.eql(u8, name, f.name)) return one;
    if (std.mem.eql(u8, name, "exact-pow")) return .{ .params = &.{ .{ .name = "base", .shape = operand }, .{ .name = "power", .shape = operand } }, .ret = .exact };
    if (std.mem.eql(u8, name, "exact-write")) return .{
        .params = &.{ .{ .name = "value", .shape = operand, .optional = true }, .{ .name = "figures", .shape = .int, .optional = true } },
        .input = .{ .optional = operand },
        .ret = written_shape,
    };
    return null;
}

/// The one value a command takes, from its argument or the pipe.
fn theValue(it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!Value {
    if (input != null and args.len > 0) return it.fail("{s}: its value comes down the pipe or as an argument, not both", .{name});
    return input orelse (if (args.len > 0) args[0] else it.fail("{s}: needs a value", .{name}));
}

pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!?Value {
    if (!std.mem.startsWith(u8, name, "exact")) return null;
    var sc = it.exactScratch();
    defer sc.deinit();
    const a = sc.allocator();
    if (std.mem.eql(u8, name, "exact")) {
        const v = try theValue(it, name, args, input);
        if (v == .exact) return v;
        return try it.exactValue(a, try it.exactOf(a, v, name, true), name);
    }
    if (std.mem.eql(u8, name, "exact-pow")) {
        const x = try it.exactOf(a, args[0], name, true);
        const y = try it.exactOf(a, args[1], name, true);
        return try it.exactValue(a, calc.vPow(a, x, y) catch |e| return it.exactFail(name, e), name);
    }
    if (std.mem.eql(u8, name, "exact-write")) {
        // `exact-write 2 [FIGURES]` reads its value as an argument; with
        // input, the one argument is the figures.
        var rest = args;
        const v = if (input) |i| i else blk: {
            if (args.len == 0) return it.fail("{s}: needs a value", .{name});
            rest = args[1..];
            break :blk args[0];
        };
        if (rest.len > 1 or (rest.len == 1 and rest[0] != .int)) return it.fail("{s}: FIGURES is an int", .{name});
        const figures: usize = if (rest.len == 1) @intCast(std.math.clamp(rest[0].int, 4, 2000)) else mshl.exact_figures;
        const x = try it.exactOf(a, v, name, true);
        const w = calc.writeVal(a, x, figures) catch |e| return it.exactFail(name, e);
        return try mshl.toValue(it.arena, Written{ .text = w.text, .whole = w.whole, .fraction = w.fraction, .approx = w.approx, .exact = w.exact });
    }
    for (funcs) |f| if (std.mem.eql(u8, name, f.name)) {
        const x = try it.exactOf(a, try theValue(it, name, args, input), name, true);
        return try it.exactValue(a, calc.func(a, f.f, x) catch |e| return it.exactFail(name, e), name);
    };
    return null;
}
