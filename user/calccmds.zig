//! calc: the `calc` command, exact arithmetic for a script
//! (lib/calc.zig). In every program that runs one: it asks nothing of
//! anything.

const std = @import("std");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const calc = mosslib.calc;
const Value = mshl.Value;

pub const command_names = [_][]const u8{ "calc", "calc-back" };

/// What `calc` answers. `whole`: `text` is all of the value (it ended,
/// or its repeating part is marked), not a cut of it.
pub const Answer = struct { text: []const u8, whole: bool, fraction: []const u8 };
/// Why not. `at` is the character where an expression stopped making
/// sense, for `syntax`; 0 otherwise.
pub const Refusal = struct { why: enum { syntax, divide_by_zero, not_whole, too_large }, at: i64 };
const result = mshl.resultShape(mshl.shapeOf(Answer), mshl.shapeOf(Refusal));

pub fn signature(name: []const u8) ?mshl.Signature {
    if (std.mem.eql(u8, name, "calc-back")) return .{ .params = &.{.{ .name = "expression", .shape = .string }}, .ret = .string };
    if (!std.mem.eql(u8, name, "calc")) return null;
    return .{ .params = &.{ .{ .name = "expression", .shape = .string }, .{ .name = "figures", .shape = .int, .optional = true } }, .ret = result };
}

pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value) mshl.Error!?Value {
    // `calc-back TEXT`: a sum with its last character taken off, a
    // whole character (`×` is two bytes): a calculator's delete key.
    if (std.mem.eql(u8, name, "calc-back")) {
        const s = args[0].str;
        var end = s.len;
        if (end > 0) end -= 1;
        while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
        return .{ .str = s[0..end] };
    }
    if (!std.mem.eql(u8, name, "calc")) return null;
    const figures: usize = if (args.len > 1 and args[1] == .int) @intCast(std.math.clamp(args[1].int, 4, 2000)) else 40;
    var at: usize = 0;
    const w = calc.calculate(it.arena, args[0].str, figures, &at) catch |err| {
        const why: @FieldType(Refusal, "why") = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => .syntax,
            error.DivideByZero => .divide_by_zero,
            error.NotWhole => .not_whole,
            error.TooLarge => .too_large,
        };
        return try it.mkResult(false, try mshl.toValue(it.arena, Refusal{ .why = why, .at = if (err == error.Syntax) @intCast(at) else 0 }));
    };
    return try it.mkResult(true, try mshl.toValue(it.arena, Answer{ .text = w.text, .whole = w.whole, .fraction = w.fraction }));
}
