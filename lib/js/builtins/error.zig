//! Error and the native error types (§20.5), with `cause` and
//! AggregateError.
const std = @import("std");
const b = @import("../builtins.zig");
const vmod = @import("../vm.zig");
const Vm = b.Vm;
const Value = b.Value;
const Error = b.Error;
const Object = b.Object;
const asObject = b.asObject;
const asString = b.asString;
const strValue = b.strValue;
const arg = b.arg;

const Kind = vmod.ErrorKind;

pub fn install(vm: *Vm) Error!void {
    const proto = vm.intrinsics.error_prototype;
    const ctor = try b.installConstructor(vm, "Error", 1, makeCtor(.Error), proto);
    try vm.defineValue(proto, "name", strValue(try vm.atom("Error")), .hidden);
    try vm.defineValue(proto, "message", strValue(vm.atoms.empty), .hidden);
    _ = try vm.defineNative(proto, "toString", 0, toString);
    _ = try vm.defineNative(ctor, "captureStackTrace", 1, captureStackTrace);
    // V8's stack trace API, which bundles call (`Error.captureStackTrace`,
    // `Error.stackTraceLimit`) and sites log (`e.stack`): the frames are
    // kept when the error is made and written out when `stack` is read.
    try vm.defineAccessor(ctor, .{ .atom = try vm.atom("stackTraceLimit") }, try vm.newNative("get stackTraceLimit", 0, getLimit, Value.undefined_), try vm.newNative("set stackTraceLimit", 1, setLimit, Value.undefined_), .{ .enumerable = true, .configurable = true });
    try vm.defineAccessor(proto, .{ .atom = try vm.atom("stack") }, try vm.newNative("get stack", 0, getStack, Value.undefined_), try vm.newNative("set stack", 1, setStack, Value.undefined_), .{ .enumerable = false, .configurable = true });
    _ = try vm.defineNative(ctor, "isError", 1, isError);
    inline for (.{
        .{ "TypeError", Kind.TypeError, "type_error_prototype" },
        .{ "RangeError", Kind.RangeError, "range_error_prototype" },
        .{ "ReferenceError", Kind.ReferenceError, "reference_error_prototype" },
        .{ "SyntaxError", Kind.SyntaxError, "syntax_error_prototype" },
        .{ "EvalError", Kind.EvalError, "eval_error_prototype" },
        .{ "URIError", Kind.URIError, "uri_error_prototype" },
    }) |e| {
        const p = @field(vm.intrinsics, e[2]);
        const c = try b.installConstructor(vm, e[0], 1, makeCtor(e[1]), p);
        _ = try vm.objects.setProto(c, ctor.asValue());
        try vm.defineValue(p, "name", strValue(try vm.atom(e[0])), .hidden);
        try vm.defineValue(p, "message", strValue(vm.atoms.empty), .hidden);
    }
    const ap = vm.intrinsics.aggregate_error_prototype;
    const ac = try b.installConstructor(vm, "AggregateError", 2, aggregateCtor, ap);
    _ = try vm.objects.setProto(ac, ctor.asValue());
    try vm.defineValue(ap, "name", strValue(try vm.atom("AggregateError")), .hidden);
    try vm.defineValue(ap, "message", strValue(vm.atoms.empty), .hidden);
}

fn defaultProto(vm: *Vm, kind: Kind) *Object {
    return switch (kind) {
        .Error => vm.intrinsics.error_prototype,
        .TypeError => vm.intrinsics.type_error_prototype,
        .RangeError => vm.intrinsics.range_error_prototype,
        .ReferenceError => vm.intrinsics.reference_error_prototype,
        .SyntaxError => vm.intrinsics.syntax_error_prototype,
        .EvalError => vm.intrinsics.eval_error_prototype,
        .URIError => vm.intrinsics.uri_error_prototype,
        .AggregateError => vm.intrinsics.aggregate_error_prototype,
    };
}

/// The shared constructor body: message, options.cause.
fn constructError(vm: *Vm, kind: Kind, message: Value, options: Value, new_target: Value, ctor_self: Value) Error!*Object {
    const nt = if (new_target.isUndefined()) ctor_self else new_target;
    const o = try vm.createFromConstructor(nt, defaultProto(vm, kind), .error_, @sizeOf(vmod.ErrorData));
    vm.captureStack(o.internal(vmod.ErrorData));
    if (!message.isUndefined()) {
        const m = try vm.toString(message);
        _ = try vm.createDataProperty(o, .{ .atom = vm.atoms.message }, strValue(m));
        _ = try vm.defineOwnProperty(o, .{ .atom = vm.atoms.message }, .{ .enumerable = false }, false);
    }
    if (options.isObject() and try vm.hasProperty(asObject(options), .{ .atom = vm.atoms.cause })) {
        const cause = try vm.get(asObject(options), .{ .atom = vm.atoms.cause }, options);
        _ = try vm.defineOwnProperty(o, .{ .atom = vm.atoms.cause }, .{ .value = cause, .writable = true, .enumerable = false, .configurable = true }, true);
    }
    return o;
}

fn makeCtor(comptime kind: Kind) vmod.NativeFn {
    return struct {
        fn f(vm: *Vm, _: Value, args: []const Value, new_target: Value) Error!Value {
            // Without `new`, the active function is the constructor itself.
            const self = if (new_target.isUndefined()) blk: {
                const name = @tagName(kind);
                break :blk try vm.get(vm.global, .{ .atom = try vm.atom(name) }, vm.global.asValue());
            } else new_target;
            return (try constructError(vm, kind, arg(args, 0), arg(args, 1), new_target, self)).asValue();
        }
    }.f;
}

fn aggregateCtor(vm: *Vm, _: Value, args: []const Value, new_target: Value) Error!Value {
    const self = if (new_target.isUndefined()) try vm.get(vm.global, .{ .atom = try vm.atom("AggregateError") }, vm.global.asValue()) else new_target;
    const o = try constructError(vm, .AggregateError, arg(args, 1), arg(args, 2), new_target, self);
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(vm.meta);
    try vm.iterableToList(arg(args, 0), &list);
    const errs = try vm.arrayFromList(list.items);
    _ = try vm.defineOwnProperty(o, .{ .atom = vm.atoms.errors }, .{ .value = errs.asValue(), .writable = true, .enumerable = false, .configurable = true }, true);
    return o.asValue();
}

fn toString(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    if (!this.isObject()) return vm.throwTypeError("Error.prototype.toString called on non-object");
    const o = asObject(this);
    const name_v = try vm.get(o, .{ .atom = vm.atoms.name }, this);
    const name = if (name_v.isUndefined()) try vm.atom("Error") else try vm.toString(name_v);
    const msg_v = try vm.get(o, .{ .atom = vm.atoms.message }, this);
    const msg = if (msg_v.isUndefined()) vm.atoms.empty else try vm.toString(msg_v);
    if (name.len == 0) return strValue(msg);
    if (msg.len == 0) return strValue(name);
    const sep = try vm.strings.fromUtf8(": ");
    return strValue(try vm.concatStrings(try vm.concatStrings(name, sep), msg));
}

fn isError(_: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const v = arg(args, 0);
    return Value.fromBool(v.isObject() and asObject(v).class == .error_);
}

fn getLimit(vm: *Vm, _: Value, _: []const Value, _: Value) Error!Value {
    return Value.fromInt(@intCast(vm.stack_trace_limit));
}

fn setLimit(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const v = arg(args, 0);
    // A limit that is not a number keeps no frames, as in V8.
    if (!v.isNumber()) {
        vm.stack_trace_limit = 0;
        return Value.undefined_;
    }
    const d = v.asNumber();
    vm.stack_trace_limit = if (std.math.isNan(d) or d <= 0) 0 else if (d >= vmod.max_stack_frames) vmod.max_stack_frames else @intFromFloat(d);
    return Value.undefined_;
}

/// `Error.prototype.stack`'s getter: "Name: message", then a line per
/// kept frame, `    at fn (url:line:col)` or `    at url:line:col`.
fn getStack(vm: *Vm, this: Value, _: []const Value, _: Value) Error!Value {
    if (!this.isObject() or asObject(this).class != .error_) return Value.undefined_;
    return strValue(try stackString(vm, asObject(this)));
}

/// Setting `stack` gives the object its own `stack` (a library that
/// rewrites it keeps what it wrote).
fn setStack(vm: *Vm, this: Value, args: []const Value, _: Value) Error!Value {
    if (!this.isObject()) return Value.undefined_;
    _ = try vm.defineOwnProperty(asObject(this), .{ .atom = try vm.atom("stack") }, .{ .value = arg(args, 0), .writable = true, .enumerable = false, .configurable = true }, false);
    return Value.undefined_;
}

/// The header (the error's `toString`, as V8 writes it) and its frames.
pub fn stackString(vm: *Vm, o: *Object) Error!*vmod.String {
    const header = toString(vm, o.asValue(), &.{}, Value.undefined_) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.Exception => blk: {
            vm.exception = Value.undefined_;
            break :blk strValue(try vm.atom("Error"));
        },
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(vm.meta);
    const h = try vm.utf8(asString(header), vm.meta);
    defer vm.meta.free(h);
    try text.appendSlice(vm.meta, h);
    const ed = o.internal(vmod.ErrorData);
    if (ed.code) |c| try appendFrame(vm, &text, c, ed.pos);
    for (ed.callers[0..ed.ncallers]) |f| if (f.code) |c| try appendFrame(vm, &text, c, f.pos);
    return vm.strings.fromUtf8(text.items);
}

fn appendFrame(vm: *Vm, text: *std.ArrayList(u8), code: *vmod.Code, pos: u32) Error!void {
    const d = code.data;
    var nb: [128]u8 = undefined;
    const name: []const u8 = if (d.name) |n| (b.utf8Buf(vm, n, &nb) catch "") else "";
    const src = d.source orelse {
        try text.print(vm.meta, "\n    at {s}", .{if (name.len > 0) name else "<anonymous>"});
        return;
    };
    const lc = src.lineCol(@min(pos, src.len));
    const file = if (src.name.len > 0) src.name else "<anonymous>";
    if (name.len > 0)
        try text.print(vm.meta, "\n    at {s} ({s}:{d}:{d})", .{ name, file, lc[0], lc[1] })
    else
        try text.print(vm.meta, "\n    at {s}:{d}:{d}", .{ file, lc[0], lc[1] });
}

/// `Error.captureStackTrace(obj)`: `obj` gets an own `stack` of the
/// frames running now (the frames above an optional function argument
/// are not hidden here).
fn captureStackTrace(vm: *Vm, _: Value, args: []const Value, _: Value) Error!Value {
    const target = arg(args, 0);
    if (!target.isObject()) return vm.throwTypeError("Invalid argument");
    const o = asObject(target);
    const tmp = try vm.objects.create(vm.intrinsics.error_prototype.asValue(), .error_, @sizeOf(vmod.ErrorData));
    vm.captureStack(tmp.internal(vmod.ErrorData));
    // The header is the target's own name and message.
    const name_v = try vm.get(o, .{ .atom = vm.atoms.name }, target);
    const msg_v = try vm.get(o, .{ .atom = vm.atoms.message }, target);
    _ = try vm.objects.defineOwn(tmp, .{ .atom = vm.atoms.name }, if (name_v.isUndefined()) strValue(try vm.atom("Error")) else strValue(try vm.toString(name_v)), .hidden);
    _ = try vm.objects.defineOwn(tmp, .{ .atom = vm.atoms.message }, if (msg_v.isUndefined()) strValue(vm.atoms.empty) else strValue(try vm.toString(msg_v)), .hidden);
    const st = try stackString(vm, tmp);
    _ = try vm.defineOwnProperty(o, .{ .atom = try vm.atom("stack") }, .{ .value = strValue(st), .writable = true, .enumerable = false, .configurable = true }, false);
    return Value.undefined_;
}
