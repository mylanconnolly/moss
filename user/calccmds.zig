//! calc: the `calc` command, exact arithmetic for a script
//! (lib/calc.zig), and the exact numbers' commands (`exact`,
//! `exact-write`, `exact-sqrt`, ...: lib/mshexact.zig, where the
//! language's own tests reach them too). In every program that runs one:
//! they ask nothing of anything.

const std = @import("std");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const calc = mosslib.calc;
const exact = mosslib.mshexact;
const Value = mshl.Value;

pub const command_names = [_][]const u8{ "calc", "calc-back" } ++ exact.command_names;

/// What `calc` answers. `whole`: `text` is all of the value (it ended,
/// or its repeating part is marked), not a cut of it. `approx`: `text`
/// is not the value's digits but the nearest short decimal, `≈ 1`, for
/// a value that could not be told from it. `exact`: a short exact form
/// of a value that is not a fraction (`2√2`, `3π/4`), or empty.
pub const Answer = struct { text: []const u8, whole: bool, fraction: []const u8, approx: bool, exact: []const u8 };
/// Why not. `at` is the character where an expression stopped making
/// sense, for `syntax`; 0 otherwise.
pub const Refusal = struct { why: enum { syntax, divide_by_zero, not_real, cannot_tell, too_large }, at: i64 };
const result = mshl.resultShape(mshl.shapeOf(Answer), mshl.shapeOf(Refusal));

pub fn signature(name: []const u8) ?mshl.Signature {
    if (exact.signature(name)) |sig| return sig;
    if (std.mem.eql(u8, name, "calc-back")) return .{ .params = &.{.{ .name = "expression", .shape = .string }}, .ret = .string };
    if (!std.mem.eql(u8, name, "calc")) return null;
    return .{ .params = &.{ .{ .name = "expression", .shape = .string }, .{ .name = "figures", .shape = .int, .optional = true } }, .ret = result };
}

pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!?Value {
    if (try exact.call(it, name, args, input)) |v| return v;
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
    // Working out a root or a sine makes and drops a good many large
    // numbers; they go in a scratch arena that is let go after, and
    // only the answer is copied into the script's memory.
    var scratch = std.heap.ArenaAllocator.init(it.heap);
    defer scratch.deinit();
    var at: usize = 0;
    const w = calc.calculate(scratch.allocator(), args[0].str, figures, &at) catch |err| {
        const why: @FieldType(Refusal, "why") = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => .syntax,
            error.DivideByZero => .divide_by_zero,
            error.NotReal => .not_real,
            error.Undecidable => .cannot_tell,
            error.TooLarge => .too_large,
        };
        return try it.mkResult(false, try mshl.toValue(it.arena, Refusal{ .why = why, .at = if (err == error.Syntax) @intCast(at) else 0 }));
    };
    const answer: Answer = .{
        .text = try it.arena.dupe(u8, w.text),
        .whole = w.whole,
        .fraction = try it.arena.dupe(u8, w.fraction),
        .approx = w.approx,
        .exact = try it.arena.dupe(u8, w.exact),
    };
    return try it.mkResult(true, try mshl.toValue(it.arena, answer));
}
