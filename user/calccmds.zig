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
/// `value`: the answer itself, an exact number, for a script to carry
/// to its next sum as that sum's `ans` (a third stays a third).
pub const Answer = struct { text: []const u8, whole: bool, fraction: []const u8, approx: bool, exact: []const u8, value: Value };
/// Why not. `at` is the character where an expression stopped making
/// sense, for `syntax`; 0 otherwise.
pub const Refusal = struct { why: enum { syntax, divide_by_zero, not_real, cannot_tell, too_large, no_answer }, at: i64 };
const result = mshl.resultShape(mshl.shapeOf(Answer), mshl.shapeOf(Refusal));
/// What `ans` may be: an exact number (a last answer's `value`), an
/// int, or nothing (there is no answer yet).
const ans_shape: mshl.Shape = .{ .one_of = &.{ .exact, .int, .nothing } };

/// A sum's value and that value written.
fn worked(a: std.mem.Allocator, src: []const u8, ans: ?calc.Val, figures: usize, at: *usize) calc.Error!struct { v: calc.Val, w: calc.Written } {
    const v = try calc.evalWith(a, src, ans, at);
    return .{ .v = v, .w = try calc.writeVal(a, v, figures) };
}

/// The answer as an exact number a script can keep, or nothing for one
/// too large to keep (written in digits, as `9^9^9` is): then there is
/// no `ans` to carry, and a sum that says `ans` is refused for it.
fn kept(it: *mshl.Interp, a: std.mem.Allocator, v: calc.Val) mshl.Error!Value {
    calc.check(a, v) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .nothing;
    const flat = calc.flatten(a, v) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .nothing;
    return .{ .exact = try it.arena.dupe(u8, flat) };
}

pub fn signature(name: []const u8) ?mshl.Signature {
    if (exact.signature(name)) |sig| return sig;
    if (std.mem.eql(u8, name, "calc-back")) return .{ .params = &.{.{ .name = "expression", .shape = .string }}, .ret = .string };
    if (!std.mem.eql(u8, name, "calc")) return null;
    return .{ .params = &.{ .{ .name = "expression", .shape = .string }, .{ .name = "figures", .shape = .int, .optional = true }, .{ .name = "ans", .shape = ans_shape, .optional = true } }, .ret = result };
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
    const sa = scratch.allocator();
    const ans: ?calc.Val = if (args.len > 2 and args[2] != .nothing) try it.exactOf(sa, args[2], "calc", false) else null;
    const vw = worked(sa, args[0].str, ans, figures, &at);
    const done = vw catch |err| {
        const why: @FieldType(Refusal, "why") = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => .syntax,
            error.DivideByZero => .divide_by_zero,
            error.NotReal => .not_real,
            error.Undecidable => .cannot_tell,
            error.TooLarge => .too_large,
            error.NoAnswer => .no_answer,
        };
        return try it.mkResult(false, try mshl.toValue(it.arena, Refusal{ .why = why, .at = if (err == error.Syntax) @intCast(at) else 0 }));
    };
    const w = done.w;
    const answer: Answer = .{
        .value = try kept(it, sa, done.v),
        .text = try it.arena.dupe(u8, w.text),
        .whole = w.whole,
        .fraction = try it.arena.dupe(u8, w.fraction),
        .approx = w.approx,
        .exact = try it.arena.dupe(u8, w.exact),
    };
    return try it.mkResult(true, try mshl.toValue(it.arena, answer));
}
