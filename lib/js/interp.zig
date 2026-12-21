//! The interpreter: `run` executes frames on the register stack until
//! the entry frame returns. Calls between JS functions push a frame and
//! continue the same loop — no Zig recursion, so JS recursion depth is
//! the stack's, not the machine's; a native that calls back into JS
//! re-enters `run` with a new entry frame. Exceptions unwind through
//! the handler stack (`pushtry`/`poptry`) frame by frame.
//!
//! Property sites carry an inline cache: a hit compares the object's
//! shape with the one the site last saw and reads the slot directly.
//! Global sites cache the global object's shape the same way, guarded
//! by the epoch of the global lexical record.
const std = @import("std");
const builtin = @import("builtin");
const vmod = @import("vm.zig");
const bytecode = @import("bytecode.zig");
const object = @import("object.zig");
const string = @import("string.zig");
const compiler = @import("compiler.zig");
const realm = @import("realm.zig");
const heap = @import("heap.zig");
const modules = @import("module.zig");
const profile = @import("profile.zig");
const Vm = vmod.Vm;
const Value = vmod.Value;
const Error = vmod.Error;
const Object = vmod.Object;
const Shape = vmod.Shape;
const Cell = vmod.Cell;
const String = vmod.String;
const Key = vmod.Key;
const Code = vmod.Code;
const Env = vmod.Env;
const Frame = vmod.Frame;
const Insn = bytecode.Insn;
const Op = bytecode.Op;
const FunctionData = vmod.FunctionData;
const Accessor = vmod.Accessor;
const asObject = Vm.asObject;
const asString = Vm.asString;
const strValue = Vm.strValue;

const max_native_depth = 200;

/// `JS_TRACE=1`: print every instruction executed (debugging).
pub var trace_enabled = false;
/// A host build's profiler counts the inline caches' runs (`JS_PROFILE_ICS`
/// and its kin): every instruction goes through the loop's top, as the
/// trace does, which costs the interpreter a third of its speed while
/// on and nothing while off (the same branch the trace already had).
pub var count_ics = false;
/// Either of those: each threaded handler falls back to the loop's top.
pub var slow_dispatch = false;

/// Run a script's (or eval's) top-level code.
pub fn runScript(vm: *Vm, code: *Code, this: Value, env: ?*Env, func: ?*Object, new_target: Value) Error!Value {
    try pushFrame(vm, code, func, this, new_target, env, vm.sp(), 0, 0, false, true, null);
    return run(vm);
}

/// `callValue` for a caller at native depth zero holding nothing the
/// collector cannot see: a plain function runs without the depth count,
/// so the collector may run inside it (see `Vm.callRooted`).
pub fn callValueRooted(vm: *Vm, f: Value, this: Value, args: []const Value) Error!Value {
    if (vm.depth != 0 or !f.isObject()) return callValue(vm, f, this, args);
    const o = asObject(f);
    if (o.class != .function) return callValue(vm, f, this, args);
    const fd = o.internal(FunctionData);
    if (fd.native != null or fd.is_class_constructor) return callValue(vm, f, this, args);
    const code = fd.code.?;
    if (isGeneratorKind(code.data.kind)) return callValue(vm, f, this, args);
    const base = try placeArgs(vm, args);
    try pushFrame(vm, code, o, try coerceThis(vm, fd, this), Value.undefined_, fd.env, base, @intCast(args.len), 0, false, true, null);
    return run(vm);
}

/// A native function's call (or construct): the depth count, the
/// current native, its realm, and what the host queued meanwhile. The
/// callers enter the profiler's category for it, when one runs, around
/// a call of their own (a guard here cost every native call a branch).
inline fn callNative(vm: *Vm, o: *Object, fd: *FunctionData, n: vmod.NativeFn, this: Value, args: []const Value, new_target: Value) Error!Value {
    if (vm.depth > max_native_depth) return vm.throwRangeError("Maximum call stack size exceeded");
    vm.depth += 1;
    defer vm.depth -= 1;
    const saved_native = vm.current_native;
    vm.current_native = o;
    defer vm.current_native = saved_native;
    // A native runs in its realm too (what it makes gets that realm's
    // prototypes).
    const caller_realm = vm.realm;
    const saved_caller = vm.native_caller;
    vm.native_caller = caller_realm;
    defer vm.native_caller = saved_caller;
    if (fd.realm) |r| vm.switchRealm(r);
    defer vm.switchRealm(caller_realm);
    const rbase = vm.reaction_count;
    return afterNative(vm, rbase, n(vm, this, args, new_target));
}

/// Call any callable with arguments from Zig.
pub fn callValue(vm: *Vm, f: Value, this: Value, args: []const Value) Error!Value {
    const o = asObject(f);
    switch (o.class) {
        .function => {
            const fd = o.internal(FunctionData);
            if (fd.native) |n| {
                if (vm.heap.prof) |p| {
                    const g = p.enterNative(vm, @intFromPtr(n), o);
                    defer g.leave();
                    return callNative(vm, o, fd, n, this, args, Value.undefined_);
                }
                return callNative(vm, o, fd, n, this, args, Value.undefined_);
            }
            if (fd.is_class_constructor) return vm.throwTypeError("Class constructor cannot be invoked without 'new'");
            const code = fd.code.?;
            if (isGeneratorKind(code.data.kind)) return realm.callGenerator(vm, o, this, args);
            // The arguments go to the stack top (unless already there) and run.
            const base = try placeArgs(vm, args);
            if (vm.depth > max_native_depth) return vm.throwRangeError("Maximum call stack size exceeded");
            vm.depth += 1;
            defer vm.depth -= 1;
            try pushFrame(vm, code, o, try coerceThis(vm, fd, this), Value.undefined_, fd.env, base, @intCast(args.len), 0, false, true, null);
            return run(vm);
        },
        .bound_function => {
            const b = o.internal(vmod.BoundData);
            const bound = b.args;
            const n = Vm.arrayLength(bound);
            if (n == 0) return callValue(vm, b.target.asValue(), b.bound_this, args);
            var list: std.ArrayList(Value) = .empty;
            defer list.deinit(vm.meta);
            try list.appendSlice(vm.meta, bound.elements.?.items()[0..n]);
            try list.appendSlice(vm.meta, args);
            return callValue(vm, b.target.asValue(), b.bound_this, list.items);
        },
        .proxy => return realm.proxyCall(vm, o, this, args),
        else => return notAFunction(vm, f),
    }
}

/// "undefined is not a function" and its kin: the callee's kind named,
/// since the site's snippet names the expression (the bare "is not a
/// function" said nothing in a log, 2026-12-18).
fn notAFunction(vm: *Vm, f: Value) Error {
    const what: []const u8 = if (f.isUndefined()) "undefined" else if (f.isNull()) "null" else if (f.isBool()) "a boolean" else if (f.isNumber()) "a number" else if (f.isString()) "a string" else if (f.isSymbol()) "a symbol" else if (f.isBigInt()) "a bigint" else "an object";
    return vm.throwTypeErrorFmt("{s} is not a function", .{what});
}

/// A slow path's nullish result, into the ring (`vmod.NullOrigin`).
noinline fn noteNullish(vm: *Vm, kind: vmod.NullOrigin.Kind, v: Value, reg: u16, obj: Value, aux: Value, key: ?*String) void {
    vm.null_ring[vm.null_next] = .{ .kind = kind, .is_null = v.isNull(), .depth = @intCast(vm.frames.items.len), .reg = reg, .obj = obj, .aux = aux, .key = key };
    vm.null_next = @intCast((vm.null_next + 1) % vmod.null_ring_len);
}

/// A read or call on the nullish value in register `reg0` is about to
/// throw: find where the value came from. The register is followed
/// back through the moves that filled it (a local the result was
/// stored in), a few instructions up the straight line before `pc`;
/// then the ring's newest record for that register in this frame is
/// the hit, or failing that the frame's newest nullish of the same
/// kind, marked inexact.
noinline fn matchNullish(vm: *Vm, code: *bytecode.CodeData, pc: u32, reg0: u16, v: Value) void {
    vm.null_hit = null;
    var reg = reg0;
    var i: u32 = pc -| 1;
    var steps: u32 = 0;
    var hops: u32 = 0;
    while (i > 0 and steps < 48 and hops < 4) : (steps += 1) {
        i -= 1;
        const in = code.insns[i];
        if (in.a != reg) continue;
        if (in.op != .mov) break;
        reg = in.b;
        hops += 1;
    }
    const depth: u32 = @intCast(vm.frames.items.len);
    var guess: ?vmod.NullOrigin = null;
    var k: u32 = 0;
    while (k < vmod.null_ring_len) : (k += 1) {
        const at = (vm.null_next + vmod.null_ring_len - 1 - k) % vmod.null_ring_len;
        var o = vm.null_ring[at];
        if (o.kind == .none or o.depth != depth or o.is_null != v.isNull()) continue;
        if (o.reg == reg or o.reg == reg0) {
            o.exact = true;
            vm.null_hit = o;
            return;
        }
        if (guess == null) guess = o;
    }
    vm.null_hit = guess;
}

/// Construct with arguments from Zig.
pub fn constructValue(vm: *Vm, f: Value, args: []const Value, new_target: Value) Error!Value {
    const o = asObject(f);
    switch (o.class) {
        .function => {
            const fd = o.internal(FunctionData);
            if (fd.native) |n| {
                if (vm.heap.prof) |p| {
                    const g = p.enterNative(vm, @intFromPtr(n), o);
                    defer g.leave();
                    return callNative(vm, o, fd, n, Value.undefined_, args, new_target);
                }
                return callNative(vm, o, fd, n, Value.undefined_, args, new_target);
            }
            const code = fd.code.?;
            const base = try placeArgs(vm, args);
            if (vm.depth > max_native_depth) return vm.throwRangeError("Maximum call stack size exceeded");
            vm.depth += 1;
            defer vm.depth -= 1;
            // The fields initializer may run JS: the arguments stay put
            // (a nested call places its own above them).
            vm.sp_extra = @intCast(args.len);
            const this = constructThis(vm, o, fd, new_target) catch |e| {
                vm.sp_extra = 0;
                return e;
            };
            vm.sp_extra = 0;
            try pushFrame(vm, code, o, this, new_target, fd.env, base, @intCast(args.len), 0, true, true, null);
            return run(vm);
        },
        .bound_function => {
            const b = o.internal(vmod.BoundData);
            const bound = b.args;
            const n = Vm.arrayLength(bound);
            var list: std.ArrayList(Value) = .empty;
            defer list.deinit(vm.meta);
            if (n > 0) try list.appendSlice(vm.meta, bound.elements.?.items()[0..n]);
            try list.appendSlice(vm.meta, args);
            const nt = if (new_target.eqlBits(f)) b.target.asValue() else new_target;
            return constructValue(vm, b.target.asValue(), list.items, nt);
        },
        .proxy => return realm.proxyConstruct(vm, o, args, new_target),
        else => return vm.throwTypeError("is not a constructor"),
    }
}

/// A native returned (or threw): what the host queued while it ran
/// runs now (`Vm.host_reactions`), with the native's result or
/// exception kept aside for it. The result stays in a local, which the
/// collector reads (the native stack is scanned).
inline fn afterNative(vm: *Vm, rbase: u32, r: Error!Value) Error!Value {
    if (vm.reaction_count == rbase) return r;
    const h = vm.host_reactions orelse return r;
    const saved = vm.exception;
    vm.exception = Value.undefined_;
    h(vm, rbase);
    vm.exception = saved;
    return r;
}

/// Where `args` sit for a call from Zig: at the stack top, copied there
/// unless they already are (a spread call staged them).
fn placeArgs(vm: *Vm, args: []const Value) Error!u32 {
    const base = vm.sp();
    if (base + args.len + 1 > vm.stack.len) return vm.throwRangeError("Maximum call stack size exceeded");
    // The two may overlap: `f.call(t, ...list)` hands on all but the
    // first of the arguments a spread call staged at this very top.
    if (args.len > 0 and args.ptr != vm.stack.ptr + base) @memmove(vm.stack[base .. base + args.len], args);
    return @intCast(base);
}

fn isGeneratorKind(k: bytecode.FunctionKind) bool {
    return switch (k) {
        .generator, .async_function, .async_generator, .async_arrow => true,
        else => false,
    };
}

/// The `this` a non-arrow function sees (§10.2.1.2 OrdinaryCallBindThis).
inline fn coerceThis(vm: *Vm, fd: *FunctionData, this: Value) Error!Value {
    switch (fd.this_mode) {
        .lexical, .strict => return this,
        .sloppy => {
            if (this.isNullish()) return vm.global.asValue();
            if (this.isObject()) return this;
            return (try vm.toObject(this)).asValue();
        },
    }
}

pub fn coerceThisFor(vm: *Vm, fd: *FunctionData, this: Value) Error!Value {
    return coerceThis(vm, fd, this);
}

/// Start a coroutine body: an entry frame with the record attached.
/// `rooted`: the caller at depth zero holds no unrooted cell (a
/// module's evaluator), so the body runs as top-level code and its
/// safe points collect — a site whose scripts are all modules filled
/// the region with nothing live otherwise (2026-09-28).
pub fn runCoroutineStart(vm: *Vm, code: *Code, f: ?*Object, this: Value, env: ?*Env, args: []const Value, co: ?*Object, rooted: bool) Error!Value {
    const base = try placeArgs(vm, args);
    if (vm.depth > max_native_depth) return vm.throwRangeError("Maximum call stack size exceeded");
    const counted = !(rooted and vm.depth == 0);
    if (counted) vm.depth += 1;
    defer if (counted) {
        vm.depth -= 1;
    };
    try pushFrame(vm, code, f, this, Value.undefined_, env, base, @intCast(args.len), 0, false, true, null);
    currentFrame(vm).co = co;
    return run(vm);
}

/// Copy a suspended coroutine's frame back onto the stack and run it.
pub fn resumeCoroutine(vm: *Vm, co_obj: *Object, value: Value, kind: u8) Error!Value {
    const co = co_obj.internal(vmod.CoroutineData);
    const base = vm.sp();
    if (@as(usize, base) + co.nregs + 1 > vm.stack.len or vm.frames.items.len >= vm.frames.capacity) return vm.throwRangeError("Maximum call stack size exceeded");
    const regs = vm.stack[base .. base + co.nregs];
    @memcpy(regs, co.savedRegs());
    const frame_index: u32 = @intCast(vm.frames.items.len);
    // The coroutine's body runs in its function's realm; the resumer's
    // comes back when the frame pops or suspends.
    const caller_realm = vm.realm;
    if (co.func) |fo| if (fo.internal(FunctionData).realm) |r| vm.switchRealm(r);
    vm.frames.appendAssumeCapacity(.{
        .realm = caller_realm,
        .code = co.code,
        .func = co.func,
        .co = co_obj,
        .pc = co.pc,
        .base = base,
        .this = co.this,
        .new_target = co.new_target,
        .env = co.env,
        .args_base = base,
        .argc = 0,
        .handlers_base = @intCast(vm.handlers.items.len),
        .ret_dst = 0,
        .is_construct = false,
        .entry = true,
        .saved_sp = base,
    });
    for (co.savedHandlers()) |h| try vm.handlers.append(vm.meta, .{ .pc = h.pc, .reg = h.reg, .env = h.env, .frame = frame_index });
    // A frame suspended at its start takes no value.
    if (co.resume_reg != 0xFFFF) {
        regs[co.resume_reg] = value;
        regs[co.kind_reg] = Value.fromInt(kind);
    }
    if (vm.depth > max_native_depth) return vm.throwRangeError("Maximum call stack size exceeded");
    vm.depth += 1;
    defer vm.depth -= 1;
    return run(vm);
}

/// Save the running frame into its coroutine record and pop it.
fn suspendFrame(vm: *Vm, frame: *Frame, pc: u32, resume_reg: u16, kind_reg: u16) Error!void {
    const co_obj = frame.co.?;
    const co = co_obj.internal(vmod.CoroutineData);
    const nregs = frame.code.data.nregs;
    if (co.regs == null or co.nregs != nregs) {
        co.nregs = nregs;
        co.regs = try vm.heap.alloc(.bytes, 16 + @as(usize, nregs) * @sizeOf(Value));
    }
    @memcpy(co.savedRegs(), vm.stack[frame.base .. frame.base + nregs]);
    const hs = vm.handlers.items[frame.handlers_base..];
    if (hs.len > 0) {
        if (co.handlers == null or co.nhandlers != hs.len) {
            co.nhandlers = @intCast(hs.len);
            co.handlers = try vm.heap.alloc(.bytes, 16 + hs.len * @sizeOf(vmod.Handler));
        }
        @memcpy(co.savedHandlers(), hs);
    } else {
        co.nhandlers = 0;
        co.handlers = null;
    }
    co.pc = pc;
    co.resume_reg = resume_reg;
    co.kind_reg = kind_reg;
    co.env = frame.env;
    co.this = frame.this;
    co.new_target = frame.new_target;
    _ = popFrame(vm);
}

/// The `this` of a [[Construct]]: a fresh object for a base
/// constructor (with its fields run), the hole for a derived one.
fn constructThis(vm: *Vm, f: *Object, fd: *FunctionData, new_target: Value) Error!Value {
    if (fd.derived) return Value.empty;
    const o = try vm.createFromConstructor(new_target, vm.intrinsics.object_prototype, .ordinary, 0);
    try initializeInstanceElements(vm, o, f);
    return o.asValue();
}

/// InitializeInstanceElements: run the class's field initializer.
fn initializeInstanceElements(vm: *Vm, o: *Object, f: *Object) Error!void {
    const fd = f.internal(FunctionData);
    if (fd.fields.isUndefined()) return;
    _ = try vm.call(fd.fields, o.asValue(), &.{});
}

/// A stub's first call: compile it against the closure's environment
/// chain (the enclosing classes' private names come from the chain too).
pub fn ensureCompiled(vm: *Vm, code: *Code, func: ?*Object) Error!void {
    if (!code.data.lazy) return;
    const pg = profile.enter(vm.heap.prof, "lazy compile", true);
    defer pg.leave();
    const env: ?*Env = if (func) |f| f.internal(FunctionData).env else null;
    var privates: std.ArrayList([]const u8) = .empty;
    defer {
        for (privates.items) |n| vm.meta.free(n);
        privates.deinit(vm.meta);
    }
    {
        const gp = profile.enter(vm.heap.prof, "lazy compile: private names", false);
        defer gp.leave();
        var cur: ?*Env = env;
        while (cur) |e| : (cur = e.parent) {
            for (e.info.names) |n| if (n.len > 0 and n.unitAt(0) == '#') {
                try privates.append(vm.meta, try vm.utf8(n, vm.meta));
            };
        }
    }
    compiler.compileLazy(vm.meta, &vm.heap, &vm.strings, code, env, privates.items, vm.compile_scratch) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return vm.throwSyntaxError(compiler.last_error),
    };
}

/// Push a frame for `code`: the register window is above the
/// current stack top; parameters are copied from the arguments.
fn pushFrame(vm: *Vm, code: *Code, func: ?*Object, this: Value, new_target: Value, env: ?*Env, args_base: u32, argc: u32, ret_dst: u16, is_construct: bool, entry: bool, saved_sp: ?u32) Error!void {
    profile.poll(vm.heap.prof, vm);
    if (code.data.lazy) try ensureCompiled(vm, code, func);
    const d = code.data;
    const base: u32 = @max(vm.sp(), args_base + argc);
    if (@as(usize, base) + d.nregs + 1 > vm.stack.len or vm.frames.items.len >= vm.frames.capacity) return vm.throwRangeError("Maximum call stack size exceeded");
    const regs = vm.stack[base .. base + d.nregs];
    const ncopy = @min(argc, d.nparams);
    if (ncopy > 0) @memcpy(regs[0..ncopy], vm.stack[args_base .. args_base + ncopy]);
    @memset(regs[ncopy..], Value.undefined_);
    // The callee runs in its function's realm; the caller's comes back
    // when the frame pops.
    const caller_realm = vm.realm;
    if (func) |fo| if (fo.internal(FunctionData).realm) |r| vm.switchRealm(r);
    vm.frames.appendAssumeCapacity(.{
        .realm = caller_realm,
        .code = code,
        .func = func,
        .pc = 0,
        .base = base,
        .this = this,
        .new_target = new_target,
        .env = env,
        .args_base = args_base,
        .argc = argc,
        .handlers_base = @intCast(vm.handlers.items.len),
        .ret_dst = ret_dst,
        .is_construct = is_construct,
        .entry = entry,
        .saved_sp = saved_sp orelse args_base,
    });
}

/// A frame returns `v`: pops it; the caller's destination gets the
/// value unless it was an entry frame, whose value is returned.
fn popFrame(vm: *Vm) Frame {
    const f = vm.frames.pop().?;
    vm.handlers.shrinkRetainingCapacity(f.handlers_base);
    vm.switchRealm(f.realm);
    return f;
}

pub fn currentFrame(vm: *Vm) *Frame {
    return &vm.frames.items[vm.frames.items.len - 1];
}

/// Execute until the current entry frame returns.
pub fn run(vm: *Vm) Error!Value {
    const entry_depth = vm.frames.items.len;
    var frame = currentFrame(vm);
    var code = frame.code.data;
    var regs: [*]Value = vm.stack.ptr + frame.base;
    var pc: u32 = frame.pc;
    // The profiler's categories below this run are not its frames'.
    const g_js = profile.enterJs(vm.heap.prof);
    defer g_js.leave();
    while (true) {
        const result = step(vm, &frame, &code, &regs, &pc, entry_depth) catch |e| switch (e) {
            error.Exception => {
                // Unwind to a handler in this run's frames.
                frame.pc = pc;
                while (true) {
                    const cur = currentFrame(vm);
                    // A termination passes every handler by (`Vm.poll`).
                    if (vm.handlers.items.len > cur.handlers_base and !vm.terminating) {
                        const h = vm.handlers.pop().?;
                        cur.pc = h.pc;
                        cur.env = h.env;
                        vm.stack[cur.base + h.reg] = vm.exception;
                        frame = cur;
                        code = cur.code.data;
                        regs = vm.stack.ptr + cur.base;
                        pc = cur.pc;
                        break;
                    }
                    const f = popFrame(vm);
                    if (f.entry or vm.frames.items.len < entry_depth) return error.Exception;
                    frame = currentFrame(vm);
                    code = frame.code.data;
                    regs = vm.stack.ptr + frame.base;
                    pc = frame.pc;
                }
                continue;
            },
            error.OutOfMemory => {
                // This run's frames go, as an exception's would with no
                // handler: until 2026-12-20 they stayed on the frame list
                // and their registers kept every cell the failed task
                // made alive (a script refused memory held all it had
                // grown, and the page's next commit was refused too).
                frame.pc = pc;
                while (vm.frames.items.len >= entry_depth) {
                    if (popFrame(vm).entry) break;
                }
                return error.OutOfMemory;
            },
        };
        if (result) |v| return v;
    }
}

/// What a host build's loop does at its top when `slow_dispatch` sends
/// every instruction there: print it, count it for the profiler.
fn slowTop(vm: *Vm, insn: Insn, frame: *Frame, code: *bytecode.CodeData, pc: u32) void {
    if (trace_enabled) std.debug.print("[{d}] pc={d} {s} {d} {d} {d} base={d} nregs={d}\n", .{ vm.frames.items.len, pc, insn.op.name(), insn.a, insn.b, insn.c, frame.base, code.nregs });
    if (count_ics) if (vm.heap.prof) |p| {
        const k: ?profile.IcKind = switch (insn.op) {
            .getprop => .get_prop,
            .setprop => .set_prop,
            .getelem => .get_elem,
            .setelem => .set_elem,
            .getglobal => .global,
            .call => .call,
            else => null,
        };
        if (k) |kk| p.icRun(kk);
    };
}

/// The dispatch loop proper; returns when an entry frame returns.
fn step(vm: *Vm, frame_p: **Frame, code_p: **bytecode.CodeData, regs_p: *[*]Value, pc_p: *u32, entry_depth: usize) Error!?Value {
    var frame = frame_p.*;
    var code = code_p.*;
    var regs = regs_p.*;
    var pc = pc_p.*;
    defer {
        frame_p.* = frame;
        code_p.* = code;
        regs_p.* = regs;
        pc_p.* = pc;
    }
    while (true) {
        var insn = code.insns[pc];
        if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) slowTop(vm, insn, frame, code, pc);
        pc += 1;
        // Where the frame's pc is needed (calls, errors), it is stored.
        sw: switch (insn.op) {
            .nop, .debugger => {
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .mov => {
                regs[insn.a] = regs[insn.b];
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldc => {
                regs[insn.a] = code.consts[insn.bc()];
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldint => {
                regs[insn.a] = Value.fromInt(@bitCast(insn.bc()));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldundef => {
                regs[insn.a] = Value.undefined_;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldnull => {
                regs[insn.a] = Value.null_;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldtrue => {
                regs[insn.a] = Value.true_;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldfalse => {
                regs[insn.a] = Value.false_;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldempty => {
                regs[insn.a] = Value.empty;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldgthis => {
                regs[insn.a] = vm.global.asValue();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldthis => {
                if (frame.this.isEmpty()) {
                    frame.pc = pc;
                    return vm.throwReferenceError("Must call super constructor in derived class before accessing 'this' or returning from derived constructor");
                }
                regs[insn.a] = frame.this;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .setthis => {
                if (!frame.this.isEmpty()) {
                    frame.pc = pc;
                    return vm.throwReferenceError("Super constructor may only be called once");
                }
                frame.this = regs[insn.a];
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldnewtarget => {
                regs[insn.a] = frame.new_target;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldfunc => {
                regs[insn.a] = if (frame.func) |f| f.asValue() else Value.undefined_;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ldhome => {
                regs[insn.a] = if (frame.func) |f| f.internal(FunctionData).home_object else Value.undefined_;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },

            // -------------------------------------------- operators
            .add => {
                const a = regs[insn.b];
                const b = regs[insn.c];
                if (a.isInt() and b.isInt()) {
                    const r = @as(i64, a.asInt()) + @as(i64, b.asInt());
                    regs[insn.a] = if (r >= std.math.minInt(i32) and r <= std.math.maxInt(i32)) Value.fromInt(@intCast(r)) else Value.fromF64(@floatFromInt(r));
                } else if (a.isNumber() and b.isNumber()) {
                    regs[insn.a] = Value.fromF64(a.asNumber() + b.asNumber());
                } else {
                    frame.pc = pc;
                    regs[insn.a] = try vm.add(a, b);
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .sub => {
                const a = regs[insn.b];
                const b = regs[insn.c];
                if (a.isInt() and b.isInt()) {
                    const r = @as(i64, a.asInt()) - @as(i64, b.asInt());
                    regs[insn.a] = if (r >= std.math.minInt(i32) and r <= std.math.maxInt(i32)) Value.fromInt(@intCast(r)) else Value.fromF64(@floatFromInt(r));
                } else if (a.isNumber() and b.isNumber()) {
                    regs[insn.a] = Value.fromF64(a.asNumber() - b.asNumber());
                } else {
                    frame.pc = pc;
                    regs[insn.a] = try vm.arith(.sub, a, b);
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .mul => {
                const a = regs[insn.b];
                const b = regs[insn.c];
                if (a.isNumber() and b.isNumber()) {
                    regs[insn.a] = Value.fromF64(a.asNumber() * b.asNumber());
                } else {
                    frame.pc = pc;
                    regs[insn.a] = try vm.arith(.mul, a, b);
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .div => {
                const a = regs[insn.b];
                const b = regs[insn.c];
                if (a.isNumber() and b.isNumber()) {
                    regs[insn.a] = Value.fromF64(a.asNumber() / b.asNumber());
                } else {
                    frame.pc = pc;
                    regs[insn.a] = try vm.arith(.div, a, b);
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .mod => {
                const a = regs[insn.b];
                const b = regs[insn.c];
                if (a.isInt() and b.isInt() and b.asInt() > 0 and a.asInt() >= 0) {
                    regs[insn.a] = Value.fromInt(@rem(a.asInt(), b.asInt()));
                } else {
                    frame.pc = pc;
                    regs[insn.a] = try vm.arith(.mod, a, b);
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .exp => {
                frame.pc = pc;
                regs[insn.a] = try vm.arith(.exp, regs[insn.b], regs[insn.c]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .shl, .shr, .ushr, .band, .bor, .bxor => {
                const a = regs[insn.b];
                const b = regs[insn.c];
                if (a.isInt() and b.isInt()) {
                    const x = a.asInt();
                    const y: u5 = @truncate(@as(u32, @bitCast(b.asInt())));
                    regs[insn.a] = switch (insn.op) {
                        .shl => Value.fromInt(x << y),
                        .shr => Value.fromInt(x >> y),
                        .ushr => Value.fromF64(@floatFromInt(@as(u32, @bitCast(x)) >> y)),
                        .band => Value.fromInt(x & b.asInt()),
                        .bor => Value.fromInt(x | b.asInt()),
                        else => Value.fromInt(x ^ b.asInt()),
                    };
                } else {
                    frame.pc = pc;
                    regs[insn.a] = try vm.arith(switch (insn.op) {
                        .shl => .shl,
                        .shr => .shr,
                        .ushr => .ushr,
                        .band => .band,
                        .bor => .bor,
                        else => .bxor,
                    }, a, b);
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .lt, .gt, .le, .ge => {
                const a = regs[insn.b];
                const b = regs[insn.c];
                if (a.isNumber() and b.isNumber()) {
                    const x = a.asNumber();
                    const y = b.asNumber();
                    regs[insn.a] = Value.fromBool(switch (insn.op) {
                        .lt => x < y,
                        .gt => x > y,
                        .le => x <= y,
                        else => x >= y,
                    });
                } else {
                    frame.pc = pc;
                    regs[insn.a] = Value.fromBool(switch (insn.op) {
                        .lt => (try vm.isLessThan(a, b, true)) orelse false,
                        .gt => (try vm.isLessThan(b, a, false)) orelse false,
                        .le => blk: {
                            const r = try vm.isLessThan(b, a, false);
                            break :blk !(r orelse true);
                        },
                        else => blk: {
                            const r = try vm.isLessThan(a, b, true);
                            break :blk !(r orelse true);
                        },
                    });
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .eq => {
                const a = regs[insn.b];
                const b = regs[insn.c];
                if ((a.isInt() and b.isInt()) or (a.isObject() and b.isObject())) {
                    regs[insn.a] = Value.fromBool(a.eqlBits(b));
                } else if (a.isNullish() or b.isNullish()) {
                    regs[insn.a] = Value.fromBool(a.isNullish() and b.isNullish());
                } else {
                    frame.pc = pc;
                    regs[insn.a] = Value.fromBool(try vm.isLooselyEqual(a, b));
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ne => {
                const a = regs[insn.b];
                const b = regs[insn.c];
                if ((a.isInt() and b.isInt()) or (a.isObject() and b.isObject())) {
                    regs[insn.a] = Value.fromBool(!a.eqlBits(b));
                } else if (a.isNullish() or b.isNullish()) {
                    regs[insn.a] = Value.fromBool(!(a.isNullish() and b.isNullish()));
                } else {
                    frame.pc = pc;
                    regs[insn.a] = Value.fromBool(!try vm.isLooselyEqual(a, b));
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .seq => {
                regs[insn.a] = Value.fromBool(vm.isStrictlyEqual(regs[insn.b], regs[insn.c]));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .sne => {
                regs[insn.a] = Value.fromBool(!vm.isStrictlyEqual(regs[insn.b], regs[insn.c]));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .in => {
                frame.pc = pc;
                const target = regs[insn.c];
                if (!target.isObject()) return vm.throwTypeError("Cannot use 'in' operator to search for a key in a non-object");
                const key = try vm.toPropertyKey(regs[insn.b]);
                regs[insn.a] = Value.fromBool(try vm.hasProperty(asObject(target), key));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .instanceof => {
                frame.pc = pc;
                regs[insn.a] = Value.fromBool(try vm.instanceOf(regs[insn.b], regs[insn.c]));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .neg => {
                frame.pc = pc;
                regs[insn.a] = try vm.negate(regs[insn.b]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .pos => {
                const v = regs[insn.b];
                if (v.isNumber()) {
                    regs[insn.a] = v;
                } else {
                    frame.pc = pc;
                    regs[insn.a] = Value.fromF64(try vm.toNumber(v));
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .tonumeric => {
                const v = regs[insn.b];
                if (v.isNumber()) {
                    regs[insn.a] = v;
                } else {
                    frame.pc = pc;
                    regs[insn.a] = try vm.toNumeric(v);
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .bnot => {
                frame.pc = pc;
                regs[insn.a] = try vm.bitNot(regs[insn.b]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .not => {
                regs[insn.a] = Value.fromBool(!vm.toBoolean(regs[insn.b]));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .typeof => {
                regs[insn.a] = strValue(vm.typeOf(regs[insn.b]));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .inc, .dec => {
                const v = regs[insn.b];
                const delta: i32 = if (insn.op == .inc) 1 else -1;
                if (v.isInt() and v.asInt() != std.math.maxInt(i32) and v.asInt() != std.math.minInt(i32)) {
                    regs[insn.a] = Value.fromInt(v.asInt() + delta);
                } else if (v.isNumber()) {
                    regs[insn.a] = Value.fromF64(v.asNumber() + @as(f64, @floatFromInt(delta)));
                } else {
                    frame.pc = pc;
                    const n = try vm.toNumeric(v);
                    const one = if (n.isBigInt()) try realm.bigintFromI64(vm, 1) else Value.fromInt(1);
                    regs[insn.a] = try vm.arith(if (insn.op == .inc) .add else .sub, n, one);
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .tostring => {
                const v = regs[insn.b];
                if (v.isString()) {
                    regs[insn.a] = v;
                } else {
                    frame.pc = pc;
                    regs[insn.a] = strValue(try vm.toString(v));
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .topropkey => {
                const v = regs[insn.b];
                if (!(v.isString() or v.isSymbol() or v.isInt())) {
                    frame.pc = pc;
                    regs[insn.a] = try keyValue(vm, try vm.toPropertyKey(v));
                } else regs[insn.a] = v;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .toobject => {
                frame.pc = pc;
                regs[insn.a] = (try vm.toObject(regs[insn.b])).asValue();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },

            // ------------------------------------------------ jumps
            .jmp => {
                const target = insn.bc();
                if (target <= pc) {
                    // A backward jump is a safe point, and where a runaway
                    // loop meets the embedder's budget.
                    vm.safePoint();
                    frame.pc = pc;
                    try vm.tick();
                    profile.poll(vm.heap.prof, vm);
                }
                pc = target;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .jt => {
                if (vm.toBoolean(regs[insn.a])) pc = insn.bc();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .isnullish => {
                regs[insn.a] = Value.fromBool(regs[insn.b].isNullish());
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .isnnullish => {
                regs[insn.a] = Value.fromBool(!regs[insn.b].isNullish());
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .jf => {
                if (!vm.toBoolean(regs[insn.a])) pc = insn.bc();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .jundef => {
                if (regs[insn.a].isUndefined()) pc = insn.bc();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .jnundef => {
                if (!regs[insn.a].isUndefined()) pc = insn.bc();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .jnullish => {
                if (regs[insn.a].isNullish()) pc = insn.bc();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .jnnullish => {
                if (!regs[insn.a].isNullish()) pc = insn.bc();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .jempty => {
                if (regs[insn.a].isEmpty()) pc = insn.bc();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .jnempty => {
                if (!regs[insn.a].isEmpty()) pc = insn.bc();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },

            // ------------------------------------------- properties
            .getprop => {
                const obj = regs[insn.b];
                const site = &code.props[insn.c];
                if (obj.isObject()) {
                    const o = asObject(obj);
                    const sh: *anyopaque = @ptrCast(o.shape);
                    if (sh == site.ic.shape) {
                        if (site.ic.holder) |h| {
                            const ho: *Object = @ptrCast(@alignCast(h));
                            if (@as(*anyopaque, @ptrCast(ho.shape)) == site.ic.holder_shape and site.ic.epoch == @as(u32, @truncate(vm.objects.proto_epoch))) {
                                regs[insn.a] = ho.slot(site.ic.slot).*;
                                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                                insn = code.insns[pc];
                                pc += 1;
                                continue :sw insn.op;
                            }
                        } else {
                            regs[insn.a] = o.slot(site.ic.slot).*;
                            if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                            insn = code.insns[pc];
                            pc += 1;
                            continue :sw insn.op;
                        }
                    } else if (site.ic.more) |m| if (moreEntry(m, sh)) |e| {
                        if (e.holder) |h| {
                            const ho: *Object = @ptrCast(@alignCast(h));
                            if (@as(*anyopaque, @ptrCast(ho.shape)) == e.holder_shape and e.epoch == @as(u32, @truncate(vm.objects.proto_epoch))) {
                                regs[insn.a] = ho.slot(e.slot).*;
                                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                                insn = code.insns[pc];
                                pc += 1;
                                continue :sw insn.op;
                            }
                        } else {
                            regs[insn.a] = o.slot(e.slot).*;
                            if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                            insn = code.insns[pc];
                            pc += 1;
                            continue :sw insn.op;
                        }
                    };
                    // An array's length is no slot: read it here, not in the
                    // slow path (every `i < a.length` of a loop went there).
                    if (o.class == .array and site.key == vm.atoms.length) {
                        regs[insn.a] = Value.fromF64(@floatFromInt(Vm.arrayLength(o)));
                        if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                        insn = code.insns[pc];
                        pc += 1;
                        continue :sw insn.op;
                    }
                } else if (site.ic.shape == @as(?*anyopaque, @ptrCast(&bytecode.string_receiver)) and obj.isString()) {
                    // A string's method or property, from its prototype chain.
                    const ho: *Object = @ptrCast(@alignCast(site.ic.holder.?));
                    if (@as(*anyopaque, @ptrCast(ho.shape)) == site.ic.holder_shape and site.ic.epoch == @as(u32, @truncate(vm.objects.proto_epoch))) {
                        regs[insn.a] = ho.slot(site.ic.slot).*;
                        if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                        insn = code.insns[pc];
                        pc += 1;
                        continue :sw insn.op;
                    }
                }
                frame.pc = pc;
                if (obj.isNullish()) matchNullish(vm, code, pc, insn.b, obj);
                const got = try getPropSlow(vm, obj, site);
                regs[insn.a] = got;
                if (got.isNullish()) noteNullish(vm, .prop, got, insn.a, obj, Value.undefined_, site.key);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .setprop => {
                const obj = regs[insn.a];
                const site = &code.props[insn.b];
                const v = regs[insn.c];
                if (obj.isObject()) {
                    const o = asObject(obj);
                    if (@as(*anyopaque, @ptrCast(o.shape)) == site.ic.shape and site.ic.holder == null) {
                        if (site.ic.add_shape) |ns| {
                            // The site adds this property: the shape moves to
                            // the child recorded, while no prototype changed.
                            if (o.extensible and @as(u32, @truncate(vm.objects.proto_epoch)) == site.ic.epoch) {
                                const child: *Shape = @ptrCast(@alignCast(ns));
                                if (child.count > Object.inline_count) {
                                    frame.pc = pc;
                                    try vm.objects.growSlots(o, child.count);
                                }
                                o.shape = child;
                                vm.heap.writeBarrier(&o.header, v);
                                o.slot(site.ic.slot).* = v;
                                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                                insn = code.insns[pc];
                                pc += 1;
                                continue :sw insn.op;
                            }
                        } else {
                            vm.heap.writeBarrier(&o.header, v);
                            o.slot(site.ic.slot).* = v;
                            if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                            insn = code.insns[pc];
                            pc += 1;
                            continue :sw insn.op;
                        }
                    }
                }
                frame.pc = pc;
                try setPropSlow(vm, obj, site, v, code.strict);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .getelem => {
                const obj = regs[insn.b];
                const key = regs[insn.c];
                if (obj.isObject() and key.isInt()) {
                    const o = asObject(obj);
                    const i = key.asInt();
                    if (i >= 0 and (o.class == .array or o.class == .ordinary)) if (o.elements) |e| if (@as(u32, @intCast(i)) < e.cap) {
                        const v = e.items()[@intCast(i)];
                        if (!v.isEmpty()) {
                            regs[insn.a] = v;
                            if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                            insn = code.insns[pc];
                            pc += 1;
                            continue :sw insn.op;
                        }
                    };
                }
                frame.pc = pc;
                if (obj.isNullish()) matchNullish(vm, code, pc, insn.b, obj);
                const got = try getElem(vm, obj, key);
                regs[insn.a] = got;
                if (got.isNullish()) noteNullish(vm, .elem, got, insn.a, obj, key, null);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .setelem => {
                const obj = regs[insn.a];
                const key = regs[insn.b];
                const v = regs[insn.c];
                if (obj.isObject() and key.isInt()) {
                    const o = asObject(obj);
                    const i = key.asInt();
                    if (i >= 0 and (o.class == .array or o.class == .ordinary) and !o.sparse_indexes and o.extensible) {
                        const ui: u32 = @intCast(i);
                        if (o.elements) |e| if (ui < e.cap and (ui < e.len or vm.lengthWritable(o))) {
                            // Within the dense part: a hole may be filled only
                            // when no prototype setter would see it — arrays
                            // whose prototype chain is the intrinsic one.
                            if (!e.items()[ui].isEmpty() or vm.arrayProtoClean()) {
                                vm.heap.writeBarrier(&o.header, v);
                                e.items()[ui] = v;
                                if (ui >= e.len) e.len = ui + 1;
                                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                                insn = code.insns[pc];
                                pc += 1;
                                continue :sw insn.op;
                            }
                        };
                        // A store past the dense part — an append at the
                        // capacity, or a digit array filled from the top down
                        // (`r[i + n] = this[i]`, Crypto's shifts): the dense
                        // part grows in place, holes up to it, as long as the
                        // gap is small (a far index is a named property).
                        const len: u32 = if (o.elements) |e| e.len else 0;
                        const cap: u32 = if (o.elements) |e| e.cap else 0;
                        if (ui >= len and ui >= cap and ui <= cap + elements_gap_max and vm.arrayProtoClean() and vm.lengthWritable(o)) {
                            frame.pc = pc;
                            const e = try vm.objects.growElements(o, ui + 1);
                            vm.heap.writeBarrier(&o.header, v);
                            e.items()[ui] = v;
                            e.len = ui + 1;
                            if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                            insn = code.insns[pc];
                            pc += 1;
                            continue :sw insn.op;
                        }
                    }
                }
                frame.pc = pc;
                try setElem(vm, obj, key, v, code.strict);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .delprop => {
                frame.pc = pc;
                const obj = regs[insn.b];
                if (obj.isNullish()) return vm.throwTypeError("Cannot convert undefined or null to object");
                const key = try vm.toPropertyKey(regs[insn.c]);
                const o = try vm.toObject(obj);
                const ok = try vm.deleteProperty(o, key);
                if (!ok and code.strict) return vm.throwTypeErrorFmt("Cannot delete property '{s}'", .{vm.keyDebug(key)});
                regs[insn.a] = Value.fromBool(ok);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .getsuper => {
                frame.pc = pc;
                const home = regs[insn.b];
                const this = regs[insn.b + 1];
                const key = try vm.toPropertyKey(regs[insn.b + 2]);
                if (!home.isObject()) return vm.throwSyntaxError("'super' keyword unexpected here");
                const proto = try vm.getPrototypeOf(asObject(home));
                if (!proto.isObject()) return vm.throwTypeError("Cannot read properties of null (super)");
                regs[insn.a] = try vm.get(asObject(proto), key, this);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .setsuper => {
                frame.pc = pc;
                const home = regs[insn.a];
                const this = regs[insn.a + 1];
                const key = try vm.toPropertyKey(regs[insn.a + 2]);
                if (!home.isObject()) return vm.throwSyntaxError("'super' keyword unexpected here");
                const proto = try vm.getPrototypeOf(asObject(home));
                if (!proto.isObject()) return vm.throwTypeError("Cannot set properties of null (super)");
                const ok = try vm.set(asObject(proto), key, regs[insn.c], this);
                if (!ok and code.strict) return vm.throwTypeError("Cannot assign to read only property (super)");
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .defown => {
                frame.pc = pc;
                const o = asObject(regs[insn.a]);
                const site = &code.props[insn.b];
                const v = regs[insn.c];
                try nameAnonymous(vm, v, .{ .atom = site.key }, null);
                _ = try vm.createDataProperty(o, .{ .atom = site.key }, v);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .defelem => {
                frame.pc = pc;
                const o = asObject(regs[insn.a]);
                const key = try vm.toPropertyKey(regs[insn.b]);
                const v = regs[insn.c];
                try nameAnonymous(vm, v, key, null);
                _ = try vm.createDataProperty(o, key, v);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .defproto => {
                frame.pc = pc;
                const v = regs[insn.b];
                if (v.isObject() or v.isNull()) _ = try vm.objects.setProto(asObject(regs[insn.a]), v);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .defgetter, .defsetter, .defgetterc, .defsetterc => {
                frame.pc = pc;
                const o = asObject(regs[insn.a]);
                const key = try vm.toPropertyKey(regs[insn.b]);
                const f = regs[insn.c];
                const is_get = insn.op == .defgetter or insn.op == .defgetterc;
                const enumerable = insn.op == .defgetter or insn.op == .defsetter;
                try nameAnonymous(vm, f, key, if (is_get) "get " else "set ");
                asObject(f).internal(FunctionData).home_object = o.asValue();
                const desc: Vm.Descriptor = if (is_get) .{ .get = f, .enumerable = enumerable, .configurable = true } else .{ .set = f, .enumerable = enumerable, .configurable = true };
                _ = try vm.defineOwnProperty(o, key, desc, true);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .defmethod, .defmethodc => {
                frame.pc = pc;
                const o = asObject(regs[insn.a]);
                const key = try vm.toPropertyKey(regs[insn.b]);
                const f = regs[insn.c];
                try nameAnonymous(vm, f, key, null);
                asObject(f).internal(FunctionData).home_object = o.asValue();
                _ = try vm.defineOwnProperty(o, key, .{ .value = f, .writable = true, .enumerable = insn.op == .defmethod, .configurable = true }, true);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .sethome => {
                asObject(regs[insn.a]).internal(FunctionData).home_object = regs[insn.b];
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .spreadobj => {
                frame.pc = pc;
                const excluded: ?*Object = if (insn.c == 0xffff) null else asObject(regs[insn.c]);
                try vm.copyDataProperties(asObject(regs[insn.a]), regs[insn.b], excluded);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .getpriv => {
                frame.pc = pc;
                regs[insn.a] = try getPrivate(vm, regs[insn.b], regs[insn.c]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .setpriv => {
                frame.pc = pc;
                try setPrivate(vm, regs[insn.a], regs[insn.b], regs[insn.c]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .haspriv => {
                frame.pc = pc;
                const target = regs[insn.c];
                if (!target.isObject()) return vm.throwTypeError("Cannot use 'in' operator to search for a private field in a non-object");
                regs[insn.a] = Value.fromBool((try vm.objects.getOwn(asObject(target), .{ .symbol = Vm.asSymbol(regs[insn.b]) })) != null);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .defpriv, .defprivmethod => {
                frame.pc = pc;
                const target = regs[insn.a];
                if (!target.isObject()) return vm.throwTypeError("Cannot define a private member on a non-object");
                const o = asObject(target);
                const sym = Vm.asSymbol(regs[insn.b]);
                if ((try vm.objects.getOwn(o, .{ .symbol = sym })) != null) return vm.throwTypeError("Cannot initialize private member twice on the same object");
                if (!try vm.objects.defineOwn(o, .{ .symbol = sym }, regs[insn.c], .{ .writable = insn.op == .defpriv, .enumerable = false, .configurable = false })) {
                    // Non-extensible objects still take private names.
                    o.extensible = true;
                    _ = try vm.objects.defineOwn(o, .{ .symbol = sym }, regs[insn.c], .{ .writable = insn.op == .defpriv, .enumerable = false, .configurable = false });
                    o.extensible = false;
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },

            // ---------------------------------------------- objects
            .newobj => {
                // A safe point at an allocation site: a bundle's top level is
                // straight-line code — no back jump, no return — and could
                // fill the region between the safe points it never reached.
                vm.safePoint();
                regs[insn.a] = (try vm.newObject()).asValue();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .newarr => {
                // A safe point at an allocation site: a bundle's top level is
                // straight-line code — no back jump, no return — and could
                // fill the region between the safe points it never reached.
                vm.safePoint();
                regs[insn.a] = (try vm.newArray(0)).asValue();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .arrpush => {
                try vm.arrayPush(asObject(regs[insn.a]), regs[insn.b]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .arrspread => {
                frame.pc = pc;
                const arr = asObject(regs[insn.a]);
                var rec = try vm.getIterator(regs[insn.b]);
                while (try vm.iteratorStepValue(&rec)) |v| try vm.arrayPush(arr, v);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .regexp => {
                frame.pc = pc;
                regs[insn.a] = try realm.newRegExp(vm, code.consts[insn.b], code.consts[insn.c]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .template => {
                const site = &code.templates[insn.bc()];
                if (site.cached.isUndefined()) site.cached = try templateObject(vm, site);
                regs[insn.a] = site.cached;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .closure => {
                // A safe point at an allocation site: a bundle's top level is
                // straight-line code — no back jump, no return — and could
                // fill the region between the safe points it never reached.
                vm.safePoint();
                frame.pc = pc;
                const f = try vm.newFunction(code.functions[insn.bc()], frame.env, Value.undefined_);
                regs[insn.a] = f.asValue();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .class => {
                // A safe point at an allocation site: a bundle's top level is
                // straight-line code — no back jump, no return — and could
                // fill the region between the safe points it never reached.
                vm.safePoint();
                frame.pc = pc;
                regs[insn.a] = try makeClass(vm, regs[insn.b], code.functions[insn.c], frame.env);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .setfields => {
                asObject(regs[insn.a]).internal(FunctionData).fields = regs[insn.b];
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .bigint => {
                frame.pc = pc;
                regs[insn.a] = try realm.bigintFromLiteral(vm, asString(code.consts[insn.bc()]));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .privname => {
                const desc = asString(code.consts[insn.bc()]);
                const sym = try vm.newSymbol(desc);
                sym.private = true;
                regs[insn.a] = Value.fromCell(&sym.header);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },

            // ------------------------------------------------ calls
            .call => {
                const f = regs[insn.b];
                const argc = insn.c;
                const args_base: u32 = frame.base + insn.b + 2;
                frame.pc = pc;
                if (f.isObject() and asObject(f).class == .function) {
                    const fo = asObject(f);
                    const fd = fo.internal(FunctionData);
                    if (fd.code) |callee| if (!fd.is_class_constructor and !isGeneratorKind(callee.data.kind)) {
                        const this = try coerceThis(vm, fd, regs[insn.b + 1]);
                        try pushFrame(vm, callee, fo, this, Value.undefined_, fd.env, args_base, argc, insn.a, false, false, null);
                        frame = currentFrame(vm);
                        code = callee.data;
                        regs = vm.stack.ptr + frame.base;
                        pc = 0;
                        if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                        insn = code.insns[pc];
                        pc += 1;
                        continue :sw insn.op;
                    };
                }
                if (f.isNullish()) matchNullish(vm, code, pc, insn.b, f);
                const recv = regs[insn.b + 1];
                const got = try callSlow(vm, f, recv, vm.stack[args_base .. args_base + argc], pc);
                regs[insn.a] = got;
                if (got.isNullish()) noteNullish(vm, .call, got, insn.a, f, recv, null);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .callspread => {
                frame.pc = pc;
                const f = regs[insn.b];
                const arr = asObject(regs[insn.b + 2]);
                const n = Vm.arrayLength(arr);
                const base = vm.sp();
                if (base + n + 1 > vm.stack.len) return vm.throwRangeError("Maximum call stack size exceeded");
                if (n > 0) @memcpy(vm.stack[base .. base + n], arr.elements.?.items()[0..n]);
                if (f.isObject() and asObject(f).class == .function) {
                    const fo = asObject(f);
                    const fd = fo.internal(FunctionData);
                    if (fd.code) |callee| if (!fd.is_class_constructor and !isGeneratorKind(callee.data.kind)) {
                        const this = try coerceThis(vm, fd, regs[insn.b + 1]);
                        try pushFrame(vm, callee, fo, this, Value.undefined_, fd.env, @intCast(base), n, insn.a, false, false, null);
                        frame = currentFrame(vm);
                        code = callee.data;
                        regs = vm.stack.ptr + frame.base;
                        pc = 0;
                        if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                        insn = code.insns[pc];
                        pc += 1;
                        continue :sw insn.op;
                    };
                }
                regs[insn.a] = try callSlow(vm, f, regs[insn.b + 1], vm.stack[base .. base + n], pc);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .new => {
                frame.pc = pc;
                const f = regs[insn.b];
                const argc = insn.c;
                const args_base: u32 = frame.base + insn.b + 1;
                if (!vm.isConstructor(f)) return vm.throwTypeError("is not a constructor");
                if (asObject(f).class == .function) {
                    const fo = asObject(f);
                    const fd = fo.internal(FunctionData);
                    if (fd.code) |callee| {
                        const this = try constructThis(vm, fo, fd, f);
                        try pushFrame(vm, callee, fo, this, f, fd.env, args_base, argc, insn.a, true, false, null);
                        frame = currentFrame(vm);
                        code = callee.data;
                        regs = vm.stack.ptr + frame.base;
                        pc = 0;
                        if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                        insn = code.insns[pc];
                        pc += 1;
                        continue :sw insn.op;
                    }
                }
                regs[insn.a] = try vm.construct(f, vm.stack[args_base .. args_base + argc], f);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .newspread => {
                frame.pc = pc;
                const f = regs[insn.b];
                const arr = asObject(regs[insn.b + 1]);
                const n = Vm.arrayLength(arr);
                const base = vm.sp();
                if (base + n + 1 > vm.stack.len) return vm.throwRangeError("Maximum call stack size exceeded");
                if (n > 0) @memcpy(vm.stack[base .. base + n], arr.elements.?.items()[0..n]);
                if (!vm.isConstructor(f)) return vm.throwTypeError("is not a constructor");
                regs[insn.a] = try vm.construct(f, vm.stack[base .. base + n], f);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .supercall, .supercallspread => {
                frame.pc = pc;
                const func = regs[insn.b];
                const new_target = regs[insn.b + 1];
                if (!func.isObject()) return vm.throwSyntaxError("'super' keyword unexpected here");
                const parent = try vm.getPrototypeOf(asObject(func));
                if (!vm.isConstructor(parent)) return vm.throwTypeError("Super constructor is not a constructor");
                var result: Value = undefined;
                if (insn.op == .supercall) {
                    const args_base: u32 = frame.base + insn.b + 2;
                    result = try vm.construct(parent, vm.stack[args_base .. args_base + insn.c], new_target);
                } else {
                    const arr = asObject(regs[insn.b + 2]);
                    const n = Vm.arrayLength(arr);
                    const base = vm.sp();
                    if (base + n + 1 > vm.stack.len) return vm.throwRangeError("Maximum call stack size exceeded");
                    if (n > 0) @memcpy(vm.stack[base .. base + n], arr.elements.?.items()[0..n]);
                    result = try vm.construct(parent, vm.stack[base .. base + n], new_target);
                }
                // The frame may have been reallocated by the construct.
                frame = currentFrame(vm);
                regs = vm.stack.ptr + frame.base;
                try initializeInstanceElements(vm, asObject(result), asObject(func));
                frame = currentFrame(vm);
                regs = vm.stack.ptr + frame.base;
                regs[insn.a] = result;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .ret, .retundef => {
                var v = if (insn.op == .ret) regs[insn.a] else Value.undefined_;
                if (frame.is_construct) {
                    if (!v.isObject()) {
                        const derived = if (frame.func) |fo| fo.internal(FunctionData).derived else false;
                        if (derived) {
                            if (!v.isUndefined()) {
                                frame.pc = pc;
                                return vm.throwTypeError("Derived constructors may only return object or undefined");
                            }
                            if (frame.this.isEmpty()) {
                                frame.pc = pc;
                                return vm.throwReferenceError("Must call super constructor in derived class before accessing 'this' or returning from derived constructor");
                            }
                        }
                        v = frame.this;
                    }
                }
                const done = popFrame(vm);
                if (done.entry or vm.frames.items.len < entry_depth) return v;
                frame = currentFrame(vm);
                code = frame.code.data;
                regs = vm.stack.ptr + frame.base;
                pc = frame.pc;
                regs[done.ret_dst] = v;
                vm.safePoint();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },

            // ----------------------------------------- environments
            .pushenv => {
                const info = code.scopes[insn.bc()];
                frame.env = try newEnv(vm, info, frame.env, frame.code);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .popenv => {
                frame.env = frame.env.?.parent;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .copyenv => {
                const e = frame.env.?;
                const ne = try newEnv(vm, e.info, e.parent, e.owner);
                @memcpy(ne.slots(), e.slots());
                frame.env = ne;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .pushwith => {
                frame.pc = pc;
                const o = try vm.toObject(regs[insn.a]);
                const e = try newEnv(vm, &realm.with_scope_info, frame.env, null);
                e.extra = &o.header;
                frame.env = e;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .getenv => {
                regs[insn.a] = frame.env.?.up(insn.b).slots()[insn.c];
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .getenvchk => {
                const e = frame.env.?.up(insn.b);
                const v = e.slots()[insn.c];
                if (v.isEmpty()) {
                    frame.pc = pc;
                    return throwTdz(vm, e.info.names[insn.c]);
                }
                regs[insn.a] = v;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .setenv => {
                const e = frame.env.?.up(insn.b);
                vm.heap.writeBarrier(e.cell(), regs[insn.a]);
                e.slots()[insn.c] = regs[insn.a];
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .setenvchk => {
                const e = frame.env.?.up(insn.b);
                if (e.slots()[insn.c].isEmpty()) {
                    frame.pc = pc;
                    return throwTdz(vm, e.info.names[insn.c]);
                }
                vm.heap.writeBarrier(e.cell(), regs[insn.a]);
                e.slots()[insn.c] = regs[insn.a];
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .chkconst => {
                frame.pc = pc;
                const e = frame.env.?.up(insn.b);
                if (e.slots()[insn.c].isEmpty()) return throwTdz(vm, e.info.names[insn.c]);
                return vm.throwTypeError("Assignment to constant variable.");
            },
            .chktdz => if (regs[insn.a].isEmpty()) {
                frame.pc = pc;
                return throwTdz(vm, asString(code.consts[insn.bc()]));
            },
            .getglobal => {
                const site = &code.globals[insn.bc()];
                if (globalSlot(vm, site)) |v| {
                    regs[insn.a] = v;
                    if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                    insn = code.insns[pc];
                    pc += 1;
                    continue :sw insn.op;
                }
                frame.pc = pc;
                regs[insn.a] = try getGlobal(vm, site, false);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .typeofglobal => {
                frame.pc = pc;
                regs[insn.a] = strValue(vm.typeOf(try getGlobal(vm, &code.globals[insn.bc()], true)));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .setglobal, .setglobalstrict => {
                const site = &code.globals[insn.bc()];
                if (globalSlotPtr(vm, site, true)) |p| {
                    vm.heap.writeBarrier(&vm.global.header, regs[insn.a]);
                    p.* = regs[insn.a];
                    if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                    insn = code.insns[pc];
                    pc += 1;
                    continue :sw insn.op;
                }
                frame.pc = pc;
                try setGlobal(vm, site, regs[insn.a], insn.op == .setglobalstrict);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .getname => {
                frame.pc = pc;
                regs[insn.a] = (try getName(vm, frame, asString(code.consts[insn.bc()]), false)).v;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .getnamethis => {
                frame.pc = pc;
                const r = try getName(vm, frame, asString(code.consts[insn.bc()]), false);
                regs[insn.a] = r.v;
                regs[insn.a + 1] = r.this;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .typeofname => {
                frame.pc = pc;
                regs[insn.a] = strValue(vm.typeOf((try getName(vm, frame, asString(code.consts[insn.bc()]), true)).v));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .setname => {
                frame.pc = pc;
                try setName(vm, frame, asString(code.consts[insn.bc()]), regs[insn.a], code.strict);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .initname => {
                frame.pc = pc;
                try initName(vm, frame, asString(code.consts[insn.bc()]), regs[insn.a]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .delname => {
                frame.pc = pc;
                regs[insn.a] = Value.fromBool(try deleteName(vm, frame, asString(code.consts[insn.bc()])));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .declvar => {
                frame.pc = pc;
                try declareVar(vm, frame, asString(code.consts[insn.bc()]), null, insn.a != 0);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .declfunc => {
                frame.pc = pc;
                try declareVar(vm, frame, asString(code.consts[insn.b]), regs[insn.c], insn.a != 0);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .decllex => {
                frame.pc = pc;
                try declareGlobalLexical(vm, asString(code.consts[insn.bc()]), insn.a != 0);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .initglobal => {
                frame.pc = pc;
                const site = &code.globals[insn.bc()];
                if (vm.global_lex.getPtr(site.name)) |lex| {
                    lex.v = regs[insn.a];
                } else {
                    _ = try vm.set(vm.global, .{ .atom = site.name }, regs[insn.a], vm.global.asValue());
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .initargs => {
                frame.pc = pc;
                regs[insn.a] = try realm.createArgumentsObject(vm, frame);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .initrest => {
                const from = insn.bc();
                const n: u32 = if (frame.argc > from) frame.argc - from else 0;
                const arr = try vm.arrayFromList(vm.stack[frame.args_base + from .. frame.args_base + from + n]);
                regs[insn.a] = arr.asValue();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },

            // ------------------------------------------- exceptions
            .throw => {
                frame.pc = pc;
                return vm.throwValue(regs[insn.a]);
            },
            .throwref => {
                frame.pc = pc;
                return throwNamed(vm, .ReferenceError, asString(code.consts[insn.bc()]), " is not defined");
            },
            .throwtype => {
                frame.pc = pc;
                var buf: [256]u8 = undefined;
                var fba = std.heap.FixedBufferAllocator.init(&buf);
                const msg = vm.utf8(asString(code.consts[insn.bc()]), fba.allocator()) catch "type error";
                return vm.throwTypeError(msg);
            },
            .pushtry => {
                try vm.handlers.append(vm.meta, .{ .pc = insn.bc(), .reg = insn.a, .env = frame.env, .frame = @intCast(vm.frames.items.len - 1) });
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .poptry => {
                _ = vm.handlers.pop();
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },

            // -------------------------------------------- iteration
            .iter => {
                frame.pc = pc;
                const rec = try vm.getIterator(regs[insn.b]);
                regs[insn.a] = rec.iterator;
                regs[insn.a + 1] = rec.next;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .iterasync => {
                frame.pc = pc;
                const rec = try realm.getAsyncIterator(vm, regs[insn.b]);
                regs[insn.a] = rec.iterator;
                regs[insn.a + 1] = rec.next;
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .iternext => {
                frame.pc = pc;
                const it = regs[insn.b];
                const next = regs[insn.b + 1];
                // The array fast path: the intrinsic array iterator over a
                // plain array with an untouched prototype.
                if (realm.arrayIteratorFast(vm, it, next)) |v| {
                    regs[insn.a] = v;
                    if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                    insn = code.insns[pc];
                    pc += 1;
                    continue :sw insn.op;
                }
                var rec = Vm.IteratorRecord{ .iterator = it, .next = next };
                const v = vm.iteratorStepValue(&rec) catch |e| {
                    regs[insn.b + 1] = Value.empty; // done: no close
                    return e;
                };
                if (v) |val| {
                    regs[insn.a] = val;
                } else {
                    regs[insn.b + 1] = Value.empty;
                    regs[insn.a] = Value.empty;
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .iterclose => {
                if (!regs[insn.a + 1].isEmpty()) {
                    frame.pc = pc;
                    regs[insn.a + 1] = Value.empty;
                    try vm.iteratorClose(.{ .iterator = regs[insn.a], .next = Value.undefined_ });
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .iterclosethrow => {
                if (!regs[insn.a + 1].isEmpty()) {
                    regs[insn.a + 1] = Value.empty;
                    vm.iteratorCloseThrow(.{ .iterator = regs[insn.a], .next = Value.undefined_ });
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .forin => {
                frame.pc = pc;
                regs[insn.a] = try realm.createForInIterator(vm, regs[insn.b]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .forinnext => {
                frame.pc = pc;
                regs[insn.a] = try realm.forInNext(vm, regs[insn.b]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },

            // ------------------------------------------- coroutines
            .genstart => {
                // Parameters are bound: make the generator object (its
                // prototype read now) and hand it back to the caller.
                const co_obj = try realm.createGeneratorObject(vm, frame.func.?);
                frame.co = co_obj;
                try suspendFrame(vm, frame, pc, 0xFFFF, 0xFFFF);
                co_obj.internal(vmod.CoroutineData).state = vmod.CoroutineData.suspended_start;
                return co_obj.asValue();
            },
            .modinit => {
                const co_obj = frame.co.?;
                try suspendFrame(vm, frame, pc, 0xFFFF, 0xFFFF);
                co_obj.internal(vmod.CoroutineData).state = vmod.CoroutineData.suspended_start;
                return Value.undefined_;
            },
            .getimport => {
                frame.pc = pc;
                const e = frame.env.?.up(insn.b);
                regs[insn.a] = try modules.readImport(vm, e.slots()[insn.c], e.info.names[insn.c]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .yield, .yieldraw => {
                const co_obj = frame.co.?;
                const co = co_obj.internal(vmod.CoroutineData);
                co.yielded = regs[insn.b];
                co.yield_raw = insn.op == .yieldraw;
                try suspendFrame(vm, frame, pc, insn.a, insn.c);
                co.state = vmod.CoroutineData.suspended_yield;
                return Value.undefined_;
            },
            .await => {
                frame.pc = pc;
                const g_await = profile.enter(vm.heap.prof, "await", false);
                defer g_await.leave();
                const co_obj = frame.co.?;
                const co = co_obj.internal(vmod.CoroutineData);
                // PromiseResolve first: its errors are thrown here, in the body.
                const p = try realm.promiseResolve(vm, regs[insn.b]);
                co.yielded = p;
                try suspendFrame(vm, frame, pc, insn.a, insn.c);
                co.state = vmod.CoroutineData.suspended_await;
                try realm.awaitValue(vm, co_obj, p);
                return Value.undefined_;
            },
            .ystep => {
                frame.pc = pc;
                regs[insn.a] = try yieldStarStep(vm, regs[insn.b], regs[insn.b + 1], @intCast(regs[insn.b + 2].asInt()), regs[insn.b + 3]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .iterstep => {
                frame.pc = pc;
                regs[insn.a] = try vm.call(regs[insn.b + 1], regs[insn.b], &.{});
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .iterresult => {
                frame.pc = pc;
                const r = regs[insn.b];
                if (!r.isObject()) return vm.throwTypeError("Iterator result is not an object");
                const done = vm.toBoolean(try vm.get(asObject(r), .{ .atom = vm.atoms.done }, r));
                regs[insn.a] = if (done) Value.empty else try vm.get(asObject(r), .{ .atom = vm.atoms.value }, r);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .iterdone => {
                frame.pc = pc;
                const r = regs[insn.b];
                if (!r.isObject()) return vm.throwTypeError("Iterator result is not an object");
                regs[insn.a] = Value.fromBool(vm.toBoolean(try vm.get(asObject(r), .{ .atom = vm.atoms.done }, r)));
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .itervalue => {
                frame.pc = pc;
                const r = regs[insn.b];
                if (!r.isObject()) return vm.throwTypeError("Iterator result is not an object");
                regs[insn.a] = try vm.get(asObject(r), .{ .atom = vm.atoms.value }, r);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .iterreturn => {
                frame.pc = pc;
                if (regs[insn.b + 1].isEmpty()) {
                    regs[insn.a] = Value.undefined_;
                } else {
                    regs[insn.b + 1] = Value.empty;
                    const ret = try vm.getMethod(regs[insn.b], .{ .atom = vm.atoms.@"return" });
                    regs[insn.a] = if (ret.isUndefined()) Value.undefined_ else try vm.call(ret, regs[insn.b], &.{});
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .chkobj => if (!regs[insn.a].isObject()) {
                frame.pc = pc;
                return vm.throwTypeError("Iterator result is not an object");
            },

            // ------------------------------------------------- misc
            .eval => {
                frame.pc = pc;
                const f = regs[insn.b];
                const args_base: u32 = frame.base + insn.b + 2;
                const args = vm.stack[args_base .. args_base + (insn.c & 0x7fff)];
                if (f.isObject() and asObject(f) == vm.intrinsics.eval) {
                    regs[insn.a] = try directEval(vm, frame, if (args.len > 0) args[0] else Value.undefined_, code.strict, insn.c & 0x8000 != 0);
                } else {
                    regs[insn.a] = try callSlow(vm, f, Value.undefined_, args, pc);
                }
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .importmeta => {
                frame.pc = pc;
                regs[insn.a] = try modules.importMeta(vm, code);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
            .importcall => {
                frame.pc = pc;
                regs[insn.a] = try modules.dynamicImport(vm, code, regs[insn.b], if (insn.c == 0xFFFF) Value.undefined_ else regs[insn.c]);
                if (comptime builtin.os.tag != .freestanding) if (slow_dispatch) continue;
                insn = code.insns[pc];
                pc += 1;
                continue :sw insn.op;
            },
        }
    }
}

/// One step of yield* (§27.5.3.7 step 7): forward the resumption to
/// the inner iterator's next/throw/return. Returns the inner result
/// object, or the hole when a `return` resumption finds no `return`
/// method (the outer generator then returns the received value).
fn yieldStarStep(vm: *Vm, iterator: Value, next: Value, kind: u8, received: Value) Error!Value {
    switch (kind) {
        0 => return vm.call(next, iterator, &.{received}),
        1 => {
            const thr = try vm.getMethod(iterator, .{ .atom = vm.atoms.throw });
            if (thr.isUndefined()) {
                // No throw method: close the iterator, then a TypeError.
                try vm.iteratorClose(.{ .iterator = iterator, .next = next });
                return vm.throwTypeError("The iterator does not provide a 'throw' method");
            }
            return vm.call(thr, iterator, &.{received});
        },
        else => {
            const ret = try vm.getMethod(iterator, .{ .atom = vm.atoms.@"return" });
            if (ret.isUndefined()) return Value.empty;
            return vm.call(ret, iterator, &.{received});
        },
    }
}

fn throwTdz(vm: *Vm, name: *String) Error {
    return throwNamed(vm, .ReferenceError, name, " before initialization");
}

fn throwNamed(vm: *Vm, kind: vmod.ErrorKind, name: *String, suffix: []const u8) Error {
    var buf: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const n = vm.utf8(name, fba.allocator()) catch "";
    var out: [300]u8 = undefined;
    const msg = std.fmt.bufPrint(&out, "{s}{s}", .{ n, suffix }) catch "error";
    return vm.throwError(kind, msg);
}

/// A key as a value a register holds (index → int, else string/symbol).
fn keyValue(vm: *Vm, k: Key) Error!Value {
    return switch (k) {
        .index => |i| if (i <= std.math.maxInt(i32)) Value.fromInt(@intCast(i)) else strValue(try vm.toString(Value.fromF64(@floatFromInt(i)))),
        .atom => |s| strValue(s),
        .symbol => |s| Value.fromCell(&s.header),
    };
}

pub fn newEnv(vm: *Vm, info: *const bytecode.ScopeInfo, parent: ?*Env, owner: ?*Code) Error!*Env {
    const n = info.names.len;
    const c = try vm.heap.alloc(.env, @sizeOf(Env) + n * @sizeOf(Value));
    const e = c.as(Env);
    e.parent = parent;
    e.info = info;
    e.extra = null;
    e.owner = owner;
    e.count = @intCast(n);
    for (e.slots(), 0..) |*s, i| s.* = if (info.lexical[i]) Value.empty else Value.undefined_;
    return e;
}

/// How far past its capacity a dense element store may land and still
/// grow the dense part (the same bound as `Objects.defineElement`).
const elements_gap_max: u32 = vmod.Objects.elements_gap_max;

/// A call that is not a plain JS-to-JS call: natives, bound
/// functions, class constructors (an error), generators, proxies.
fn callSlow(vm: *Vm, f: Value, this: Value, args: []const Value, pc: u32) Error!Value {
    _ = pc;
    profile.icMiss(vm.heap.prof, .call);
    if (!vm.isCallable(f)) return notAFunction(vm, f);
    return callValue(vm, f, this, args);
}

/// A slow property read with cache fill.
fn getPropSlow(vm: *Vm, obj: Value, site: *bytecode.PropSite) Error!Value {
    // Two instances: the one the profiler counts in, and one with no
    // trace of it (its few branches cost a polymorphic site 10%).
    if (vm.heap.prof) |p| {
        const pg = p.enterSite(profile.site("property get (cache miss)", false));
        defer pg.leave();
        profile.icMiss(p, .get_prop);
        return getPropSlowAt(vm, obj, site, true);
    }
    return getPropSlowAt(vm, obj, site, false);
}

fn getPropSlowAt(vm: *Vm, obj: Value, site: *bytecode.PropSite, comptime prof: bool) Error!Value {
    const key: Key = .{ .atom = site.key };
    if (obj.isObject()) {
        const o = asObject(obj);
        // A site past its four entries: the VM's megamorphic cache, keyed
        // by (shape, name) for every site.
        const me = &vm.mega_ic[megaIndex(o.shape, site.key)];
        if (me.shape == @as(?*anyopaque, @ptrCast(o.shape)) and me.key == site.key) {
            if (me.holder) |h| {
                const ho: *Object = @ptrCast(@alignCast(h));
                if (@as(*anyopaque, @ptrCast(ho.shape)) == me.holder_shape and me.epoch == @as(u32, @truncate(vm.objects.proto_epoch))) {
                    if (prof) profile.getMiss(vm.heap.prof, .megamorphic);
                    return ho.slot(me.slot).*;
                }
            } else {
                if (prof) profile.getMiss(vm.heap.prof, .megamorphic);
                return o.slot(me.slot).*;
            }
        }
        // Walk the chain for a cacheable data property.
        var cur: *Object = o;
        var depth: u32 = 0;
        while (true) : (depth += 1) {
            if (cur.class == .proxy or cur.class == .typed_array or cur.class == .namespace) break;
            if (cur.class == .array and site.key == vm.atoms.length) {
                if (prof) profile.getMiss(vm.heap.prof, .array_length);
                return Value.fromF64(@floatFromInt(Vm.arrayLength(cur)));
            }
            if (cur.class == .arguments and cur == o) break;
            if (try vm.objects.getOwn(cur, key)) |own| {
                if (own.attrs.accessor) {
                    if (prof) profile.getMiss(vm.heap.prof, .accessor);
                    const acc = own.val.asCell().as(Accessor);
                    if (acc.get.isUndefined()) return Value.undefined_;
                    return vm.call(acc.get, obj, &.{});
                }
                // A receiver of its own layout (a dictionary) cannot be
                // keyed on; a holder up the chain can, a dictionary too,
                // since every change to a prototype bumps the epoch the
                // entry carries (Array.prototype and the DOM's are
                // dictionaries: every `a.push` missed until 2026-12-18).
                const cacheable = !o.shape.dictionary and (cur != o or !cur.shape.dictionary);
                if (prof) profile.getMiss(vm.heap.prof, if (cacheable) .filled else .dictionary);
                if (own.slot) |slot| if (cacheable) {
                    fillRead(vm, site, @ptrCast(o.shape), if (cur == o) null else cur, slot) catch {};
                    me.* = .{ .shape = @ptrCast(o.shape), .key = site.key, .slot = slot, .holder = if (cur == o) null else @ptrCast(cur), .holder_shape = @ptrCast(cur.shape), .epoch = @truncate(vm.objects.proto_epoch) };
                };
                return own.val;
            }
            const p = cur.shape.proto;
            if (!p.isObject()) {
                if (prof) profile.getMiss(vm.heap.prof, .absent);
                if (site.key.watched) if (vm.on_watched_miss) |h| h(vm, o, site.key);
                return Value.undefined_;
            }
            cur = asObject(p);
        }
        if (prof) profile.getMiss(vm.heap.prof, .exotic);
        return vm.get(o, key, obj);
    }
    if (prof) profile.getMiss(vm.heap.prof, .primitive);
    if (obj.isString()) {
        if (site.key == vm.atoms.length) return Value.fromInt(@intCast(asString(obj).len));
        // A method of strings: found on the chain from String.prototype
        // and cached under the string receiver's own mark, the holder
        // named even when it is String.prototype itself.
        var cur: *Object = vm.intrinsics.string_prototype;
        while (cur.class == .ordinary or cur.class == .string) {
            if (try vm.objects.getOwn(cur, key)) |own| {
                if (own.attrs.accessor) break;
                if (own.slot) |slot| fillRead(vm, site, @ptrCast(&bytecode.string_receiver), cur, slot) catch {};
                return own.val;
            }
            const p = cur.shape.proto;
            if (!p.isObject()) break;
            cur = asObject(p);
        }
    }
    return vm.getV(obj, key);
}

/// The entry past the first that holds `shape`, if one does.
inline fn moreEntry(m: *bytecode.IcMore, shape: *anyopaque) ?*bytecode.IcEntry {
    inline for (0..m.e.len) |k| if (m.e[k].shape == shape) return &m.e[k];
    return null;
}

/// The megamorphic cache's slot for (shape, name): both are cells, at
/// least 16 bytes apart.
inline fn megaIndex(shape: *Shape, key: *String) usize {
    const h = (@intFromPtr(shape) >> 4) *% 0x9E3779B97F4A7C15 ^ (@intFromPtr(key) >> 4);
    return @intCast((h *% 0x9E3779B97F4A7C15) >> (64 - vmod.Vm.mega_bits));
}

/// A read site's cache filled: the first entry when it is free (or held
/// by a store's add), else the second, made when first needed. A holder
/// entry carries the prototypes' epoch.
fn fillRead(vm: *Vm, site: *bytecode.PropSite, shape: *anyopaque, holder: ?*Object, slot: u32) Error!void {
    const epoch: u32 = @truncate(vm.objects.proto_epoch);
    // The first entry, then the second; a third shape replaces the
    // second (the first stays: a site's steadiest shape is usually the
    // one it saw first).
    const first_free = site.ic.shape == null or site.ic.add_shape != null;
    if (first_free) {
        site.ic.shape = shape;
        site.ic.slot = slot;
        site.ic.add_shape = null;
        site.ic.holder = if (holder) |h| @ptrCast(h) else null;
        if (holder) |h| site.ic.holder_shape = @ptrCast(h.shape);
        site.ic.epoch = epoch;
        return;
    }
    // A string's entry takes the first place back when it was its own
    // (the second entry is read only for objects).
    if (shape == @as(*anyopaque, @ptrCast(&bytecode.string_receiver))) {
        if (site.ic.shape == shape) {
            site.ic.slot = slot;
            site.ic.holder = @ptrCast(holder.?);
            site.ic.holder_shape = @ptrCast(holder.?.shape);
            site.ic.epoch = epoch;
        }
        return;
    }
    const m = site.ic.more orelse blk: {
        const nm = try vm.meta.create(bytecode.IcMore);
        nm.* = .{};
        site.ic.more = nm;
        break :blk nm;
    };
    // A free entry, else the next in turn.
    const k: usize = for (m.e, 0..) |e, i| {
        if (e.shape == null) break i;
    } else blk: {
        const n = m.next;
        m.next = @intCast((n + 1) % m.e.len);
        break :blk n;
    };
    m.e[k] = .{ .shape = shape, .slot = slot, .holder = if (holder) |h| @ptrCast(h) else null, .holder_shape = if (holder) |h| @ptrCast(h.shape) else null, .epoch = epoch };
}

fn setPropSlow(vm: *Vm, obj: Value, site: *bytecode.PropSite, v: Value, strict: bool) Error!void {
    const pg = profile.enter(vm.heap.prof, "property set (cache miss)", false);
    defer pg.leave();
    profile.icMiss(vm.heap.prof, .set_prop);
    const key: Key = .{ .atom = site.key };
    if (obj.isObject()) {
        const o = asObject(obj);
        if (o.class != .proxy and o.class != .array and o.class != .arguments and o.class != .typed_array) {
            if (try vm.objects.getOwn(o, key)) |own| {
                if (!own.attrs.accessor and own.attrs.writable and own.slot != null) {
                    if (!o.shape.dictionary) {
                        site.ic.shape = @ptrCast(o.shape);
                        site.ic.slot = own.slot.?;
                        site.ic.holder = null;
                        site.ic.add_shape = null;
                    }
                    vm.heap.writeBarrier(&o.header, v);
                    o.slot(own.slot.?).* = v;
                    return;
                }
            } else if (o.extensible and !o.shape.dictionary) {
                // Not own: the ordinary set may add it. When it did — the
                // shape is now a child of the old one keyed by this name —
                // the site remembers the transition (the chain had no setter
                // or read-only property, or nothing would have been added).
                const old_shape = o.shape;
                const epoch = vm.objects.proto_epoch;
                try vm.setV(obj, key, v, strict);
                const ns = o.shape;
                if (ns != old_shape and ns.parent == old_shape and !ns.dictionary and ns.key_kind == 1 and ns.key_cell == @as(?*Cell, @ptrCast(site.key)) and vm.objects.proto_epoch == epoch) {
                    site.ic.shape = @ptrCast(old_shape);
                    site.ic.slot = ns.slot;
                    site.ic.holder = null;
                    site.ic.add_shape = @ptrCast(ns);
                    site.ic.epoch = @truncate(epoch);
                }
                return;
            }
        }
    }
    try vm.setV(obj, key, v, strict);
}

fn getElem(vm: *Vm, obj: Value, key: Value) Error!Value {
    if (obj.isNullish()) {
        // The key named when it is a string (a number is what an index
        // usually is; a symbol has no cheap name).
        var buf: [96]u8 = undefined;
        const name: []const u8 = if (key.isString()) @import("builtins.zig").utf8Clip(vm, Vm.asString(key), &buf) else if (key.isNumber()) (std.fmt.bufPrint(&buf, "{d}", .{key.asNumber()}) catch "?") else "?";
        return vm.throwTypeErrorFmt("Cannot read properties of {s} (reading '{s}')", .{ if (obj.isNull()) "null" else "undefined", name });
    }
    const pg = profile.enter(vm.heap.prof, "element get (slow)", false);
    defer pg.leave();
    profile.icMiss(vm.heap.prof, .get_elem);
    const k = try vm.toPropertyKey(key);
    return vm.getV(obj, k);
}

fn setElem(vm: *Vm, obj: Value, key: Value, v: Value, strict: bool) Error!void {
    if (obj.isNullish()) return vm.throwTypeErrorFmt("Cannot set properties of {s}", .{if (obj.isNull()) "null" else "undefined"});
    const pg = profile.enter(vm.heap.prof, "element set (slow)", false);
    defer pg.leave();
    profile.icMiss(vm.heap.prof, .set_elem);
    const k = try vm.toPropertyKey(key);
    try vm.setV(obj, k, v, strict);
}

/// SetFunctionName for an anonymous function defined under a key.
fn nameAnonymous(vm: *Vm, v: Value, key: Key, prefix: ?[]const u8) Error!void {
    if (!v.isObject()) return;
    const o = asObject(v);
    if (o.class != .function) return;
    const fd = o.internal(FunctionData);
    const code = fd.code orelse return;
    if (code.data.name != null) return;
    // Already named by an earlier definition.
    if (try vm.objects.getOwn(o, .{ .atom = vm.atoms.name })) |own| {
        if (!own.val.isString() or asString(own.val).len != 0) {
            if (prefix == null) return;
            if (asString(own.val).len != 0) return;
        }
    }
    var name: *String = switch (key) {
        .atom => |s| s,
        .index => |i| try vm.toString(Value.fromF64(@floatFromInt(i))),
        .symbol => |s| blk: {
            if (s.description) |d| {
                const open = try vm.strings.fromUtf8("[");
                const close = try vm.strings.fromUtf8("]");
                break :blk try vm.strings.concat(try vm.strings.concat(open, d), close);
            }
            break :blk vm.atoms.empty;
        },
    };
    if (prefix) |p| name = try vm.strings.concat(try vm.strings.fromUtf8(p), name);
    _ = try vm.objects.defineOwnForce(o, .{ .atom = vm.atoms.name }, strValue(name), .{ .writable = false, .enumerable = false, .configurable = true });
}

fn getPrivate(vm: *Vm, target: Value, key: Value) Error!Value {
    if (!target.isObject()) return vm.throwTypeError("Cannot read private member from a non-object");
    const o = asObject(target);
    const own = (try vm.objects.getOwn(o, .{ .symbol = Vm.asSymbol(key) })) orelse return vm.throwTypeError("Cannot read private member from an object whose class did not declare it");
    if (own.attrs.accessor) {
        const acc = own.val.asCell().as(Accessor);
        if (acc.get.isUndefined()) return vm.throwTypeError("Private accessor was defined without a getter");
        return vm.call(acc.get, target, &.{});
    }
    return own.val;
}

fn setPrivate(vm: *Vm, target: Value, key: Value, v: Value) Error!void {
    if (!target.isObject()) return vm.throwTypeError("Cannot write private member to a non-object");
    const o = asObject(target);
    const k: Key = .{ .symbol = Vm.asSymbol(key) };
    const own = (try vm.objects.getOwn(o, k)) orelse return vm.throwTypeError("Cannot write private member to an object whose class did not declare it");
    if (own.attrs.accessor) {
        const acc = own.val.asCell().as(Accessor);
        if (acc.set.isUndefined()) return vm.throwTypeError("Private accessor was defined without a setter");
        _ = try vm.call(acc.set, target, &.{v});
        return;
    }
    if (!own.attrs.writable) return vm.throwTypeError("Private method is not writable");
    vm.heap.writeBarrier(&o.header, v);
    o.slot(own.slot.?).* = v;
}

/// GetTemplateObject (§13.2.8.4).
fn templateObject(vm: *Vm, site: *bytecode.TemplateSite) Error!Value {
    const cooked = try vm.newArray(0);
    const raw = try vm.newArray(0);
    for (site.cooked, 0..) |cs, i| {
        try vm.arrayPush(cooked, if (cs) |s| strValue(s) else Value.undefined_);
        try vm.arrayPush(raw, strValue(site.raw[i]));
    }
    try realm.freezeArray(vm, raw);
    _ = try vm.objects.defineOwn(cooked, .{ .atom = vm.atoms.raw }, raw.asValue(), .frozen);
    try realm.freezeArray(vm, cooked);
    return cooked.asValue();
}

/// ClassDefinitionEvaluation's constructor and prototype setup.
fn makeClass(vm: *Vm, parent: Value, ctor_code: *Code, env: ?*Env) Error!Value {
    var proto_parent: Value = vm.intrinsics.object_prototype.asValue();
    var ctor_parent: Value = vm.intrinsics.function_prototype.asValue();
    if (!parent.isEmpty()) {
        if (parent.isNull()) {
            proto_parent = Value.null_;
        } else {
            if (!vm.isConstructor(parent)) return vm.throwTypeError("Class extends value is not a constructor or null");
            const pp = try vm.get(asObject(parent), .{ .atom = vm.atoms.prototype }, parent);
            if (!pp.isObject() and !pp.isNull()) return vm.throwTypeError("Class extends value does not have valid prototype property");
            proto_parent = pp;
            ctor_parent = parent;
        }
    }
    const proto = try vm.objects.create(proto_parent, .ordinary, 0);
    const f = try vm.newFunction(ctor_code, env, proto.asValue());
    _ = try vm.objects.setProto(f, ctor_parent);
    // A class's prototype property is not writable.
    _ = try vm.objects.defineOwnForce(f, .{ .atom = vm.atoms.prototype }, proto.asValue(), .frozen);
    _ = try vm.objects.defineOwn(proto, .{ .atom = vm.atoms.constructor }, f.asValue(), .hidden);
    return f.asValue();
}

// ------------------------------------------------------------ globals

/// A global site's cache: what it read last, while still true. Two
/// kinds of entry, both valid for one epoch of the global lexical record
/// (a new top-level let, const or class bumps it, and the record's
/// entries stay where they are between bumps):
///   - a global lexical binding: `shape` is `global_lex_mark`,
///     `holder_shape` the binding's entry (read when initialised, its
///     TDZ the slow path's to throw; written unless it is const);
///   - a data property of the global object: the global's shape and the
///     slot, `epoch` the objects' dictionary epoch (the global is a
///     dictionary on every page — past 32 properties — and its slots
///     stay put until a property is deleted or redefined, which bumps
///     it), and `add_shape` set when the property is writable.
/// Global reads never hit their cache until 2026-12-18 (the dictionary
/// global was not cacheable, the lexical record was looked up by name
/// every time).
pub var global_lex_mark: u8 = 0;

inline fn globalSlotPtr(vm: *Vm, site: *bytecode.GlobalSite, for_write: bool) ?*Value {
    if (site.ic.holder != @as(?*anyopaque, @ptrFromInt(vm.global_lex_epoch))) return null;
    if (site.ic.shape == @as(?*anyopaque, @ptrCast(&global_lex_mark))) {
        const lex: *Vm.GlobalLex = @ptrCast(@alignCast(site.ic.holder_shape.?));
        if (lex.v.isEmpty() or (for_write and lex.is_const)) return null;
        return &lex.v;
    }
    if (site.ic.shape == @as(*anyopaque, @ptrCast(vm.global.shape)) and site.ic.epoch == @as(u32, @truncate(vm.objects.dict_epoch))) {
        if (for_write and site.ic.add_shape == null) return null;
        return vm.global.slot(site.ic.slot);
    }
    return null;
}

inline fn globalSlot(vm: *Vm, site: *bytecode.GlobalSite) ?Value {
    const p = globalSlotPtr(vm, site, false) orelse return null;
    return p.*;
}

/// Fill a global site's cache (see `globalSlotPtr`). A data property
/// that is writable is marked so for stores (`add_shape`, unused by a
/// global site otherwise, set to the global's shape).
fn fillGlobal(vm: *Vm, site: *bytecode.GlobalSite) Error!void {
    site.ic.holder = @ptrFromInt(vm.global_lex_epoch);
    if (vm.global_lex.getPtr(site.name)) |lex| {
        site.ic.shape = @ptrCast(&global_lex_mark);
        site.ic.holder_shape = @ptrCast(lex);
        return;
    }
    const own = (try vm.objects.getOwn(vm.global, .{ .atom = site.name })) orelse {
        site.ic.shape = null;
        return;
    };
    const slot = own.slot orelse {
        site.ic.shape = null;
        return;
    };
    if (own.attrs.accessor) {
        site.ic.shape = null;
        return;
    }
    site.ic.shape = @ptrCast(vm.global.shape);
    site.ic.slot = slot;
    site.ic.epoch = @truncate(vm.objects.dict_epoch);
    site.ic.add_shape = if (own.attrs.writable) @ptrCast(vm.global.shape) else null;
}

fn getGlobal(vm: *Vm, site: *bytecode.GlobalSite, for_typeof: bool) Error!Value {
    const pg = profile.enter(vm.heap.prof, "global get (cache miss)", false);
    defer pg.leave();
    profile.icMiss(vm.heap.prof, .global);
    if (vm.global_lex.get(site.name)) |lex| {
        if (lex.v.isEmpty()) return throwTdz(vm, site.name);
        try fillGlobal(vm, site);
        return lex.v;
    }
    const key: Key = .{ .atom = site.name };
    if (try vm.objects.getOwn(vm.global, key)) |own| {
        if (!own.attrs.accessor) {
            try fillGlobal(vm, site);
            return own.val;
        }
    }
    if (try vm.hasProperty(vm.global, key)) return vm.get(vm.global, key, vm.global.asValue());
    if (for_typeof) return Value.undefined_;
    return throwNamed(vm, .ReferenceError, site.name, " is not defined");
}

fn setGlobal(vm: *Vm, site: *bytecode.GlobalSite, v: Value, strict: bool) Error!void {
    const pg = profile.enter(vm.heap.prof, "global set", false);
    defer pg.leave();
    if (vm.global_lex.getPtr(site.name)) |lex| {
        if (lex.v.isEmpty()) return throwTdz(vm, site.name);
        if (lex.is_const) return vm.throwTypeError("Assignment to constant variable.");
        lex.v = v;
        try fillGlobal(vm, site);
        return;
    }
    const key: Key = .{ .atom = site.name };
    if (strict and !try vm.hasProperty(vm.global, key)) return throwNamed(vm, .ReferenceError, site.name, " is not defined");
    const ok = try vm.set(vm.global, key, v, vm.global.asValue());
    if (!ok and strict) return vm.throwTypeError("Cannot assign to read only property");
    if (ok) try fillGlobal(vm, site);
}

const NameResult = struct { v: Value, this: Value = Value.undefined_ };

/// Resolve a name through the runtime environment chain (with, eval).
fn getName(vm: *Vm, frame: *Frame, name: *String, for_typeof: bool) Error!NameResult {
    const pg = profile.enter(vm.heap.prof, "name lookup (with, eval)", false);
    defer pg.leave();
    var cur: ?*Env = frame.env;
    while (cur) |e| : (cur = e.parent) {
        if (e.info.is_with) {
            const o: *Object = @ptrCast(@alignCast(e.extra.?));
            if (try withHas(vm, o, name)) return .{ .v = try vm.get(o, .{ .atom = name }, o.asValue()), .this = o.asValue() };
            continue;
        }
        for (e.info.names, 0..) |n, i| if (n == name) {
            const v = e.slots()[i];
            if (v.isEmpty()) return throwTdz(vm, name);
            return .{ .v = v };
        };
        if (e.extra) |x| {
            const o: *Object = @ptrCast(@alignCast(x));
            if (try vm.objects.getOwn(o, .{ .atom = name })) |own| return .{ .v = own.val };
        }
    }
    // Implicit bindings without a slot: the frame's.
    if (name == vm.atoms.this_) {
        if (frame.this.isEmpty()) return vm.throwReferenceError("Must call super constructor in derived class before accessing 'this'");
        return .{ .v = frame.this };
    }
    if (name == vm.atoms.new_target) return .{ .v = frame.new_target };
    if (name == vm.atoms.home) return .{ .v = if (frame.func) |f| f.internal(FunctionData).home_object else Value.undefined_ };
    if (name == vm.atoms.func) return .{ .v = if (frame.func) |f| f.asValue() else Value.undefined_ };
    if (vm.global_lex.get(name)) |lex| {
        if (lex.v.isEmpty()) return throwTdz(vm, name);
        return .{ .v = lex.v };
    }
    const key: Key = .{ .atom = name };
    if (try vm.hasProperty(vm.global, key)) return .{ .v = try vm.get(vm.global, key, vm.global.asValue()) };
    if (for_typeof) return .{ .v = Value.undefined_ };
    return throwNamed(vm, .ReferenceError, name, " is not defined");
}

/// HasBinding of an object environment: the property, minus
/// @@unscopables.
fn withHas(vm: *Vm, o: *Object, name: *String) Error!bool {
    if (!try vm.hasProperty(o, .{ .atom = name })) return false;
    const uns = try vm.get(o, .{ .symbol = vm.symbols.unscopables }, o.asValue());
    if (uns.isObject()) {
        const blocked = try vm.get(asObject(uns), .{ .atom = name }, uns);
        if (vm.toBoolean(blocked)) return false;
    }
    return true;
}

fn setName(vm: *Vm, frame: *Frame, name: *String, v: Value, strict: bool) Error!void {
    var cur: ?*Env = frame.env;
    while (cur) |e| : (cur = e.parent) {
        if (e.info.is_with) {
            const o: *Object = @ptrCast(@alignCast(e.extra.?));
            if (try withHas(vm, o, name)) {
                const ok = try vm.set(o, .{ .atom = name }, v, o.asValue());
                if (!ok and strict) return vm.throwTypeError("Cannot assign to read only property");
                return;
            }
            continue;
        }
        for (e.info.names, 0..) |n, i| if (n == name) {
            if (e.slots()[i].isEmpty()) return throwTdz(vm, name);
            if (e.info.consts[i]) {
                if (strict or !e.info.lexical[i] or true) {
                    // A named function expression's own name is a silent
                    // non-write in sloppy code; consts throw.
                    if (e.info.lexical[i]) return vm.throwTypeError("Assignment to constant variable.");
                    if (strict) return vm.throwTypeError("Assignment to constant variable.");
                    return;
                }
            }
            vm.heap.writeBarrier(e.cell(), v);
            e.slots()[i] = v;
            return;
        };
        if (e.extra) |x| {
            const o: *Object = @ptrCast(@alignCast(x));
            if ((try vm.objects.getOwn(o, .{ .atom = name })) != null) {
                _ = try vm.objects.defineOwn(o, .{ .atom = name }, v, .default);
                return;
            }
        }
    }
    if (name == vm.atoms.this_) {
        if (!frame.this.isEmpty()) return vm.throwReferenceError("Super constructor may only be called once");
        frame.this = v;
        return;
    }
    if (vm.global_lex.getPtr(name)) |lex| {
        if (lex.v.isEmpty()) return throwTdz(vm, name);
        if (lex.is_const) return vm.throwTypeError("Assignment to constant variable.");
        lex.v = v;
        return;
    }
    const key: Key = .{ .atom = name };
    if (strict and !try vm.hasProperty(vm.global, key)) return throwNamed(vm, .ReferenceError, name, " is not defined");
    const ok = try vm.set(vm.global, key, v, vm.global.asValue());
    if (!ok and strict) return vm.throwTypeError("Cannot assign to read only property");
}

/// InitializeBinding by name: the nearest declarative slot, else the
/// global lexical record, else the global object.
fn initName(vm: *Vm, frame: *Frame, name: *String, v: Value) Error!void {
    var cur: ?*Env = frame.env;
    while (cur) |e| : (cur = e.parent) {
        if (e.info.is_with) continue;
        for (e.info.names, 0..) |n, i| if (n == name) {
            vm.heap.writeBarrier(e.cell(), v);
            e.slots()[i] = v;
            return;
        };
        if (e.extra) |x| {
            const o: *Object = @ptrCast(@alignCast(x));
            if ((try vm.objects.getOwn(o, .{ .atom = name })) != null) {
                _ = try vm.objects.defineOwn(o, .{ .atom = name }, v, .default);
                return;
            }
        }
    }
    if (vm.global_lex.getPtr(name)) |lex| {
        lex.v = v;
        return;
    }
    _ = try vm.set(vm.global, .{ .atom = name }, v, vm.global.asValue());
}

fn deleteName(vm: *Vm, frame: *Frame, name: *String) Error!bool {
    var cur: ?*Env = frame.env;
    while (cur) |e| : (cur = e.parent) {
        if (e.info.is_with) {
            const o: *Object = @ptrCast(@alignCast(e.extra.?));
            if (try withHas(vm, o, name)) return vm.deleteProperty(o, .{ .atom = name });
            continue;
        }
        for (e.info.names) |n| if (n == name) return false;
        if (e.extra) |x| {
            const o: *Object = @ptrCast(@alignCast(x));
            if ((try vm.objects.getOwn(o, .{ .atom = name })) != null) return vm.objects.delete(o, .{ .atom = name });
        }
    }
    if (vm.global_lex.contains(name)) return false;
    const key: Key = .{ .atom = name };
    if (try vm.hasOwnProperty(vm.global, key)) return vm.deleteProperty(vm.global, key);
    return true;
}

/// A script's top-level let/const/class: a global lexical binding in
/// its temporal dead zone (GlobalDeclarationInstantiation steps 5–13).
fn declareGlobalLexical(vm: *Vm, name: *String, is_const: bool) Error!void {
    if (vm.global_lex.contains(name)) return throwNamed(vm, .SyntaxError, name, " has already been declared");
    if (try vm.getOwnProperty(vm.global, .{ .atom = name })) |own| {
        if (!own.attrs.configurable) return throwNamed(vm, .SyntaxError, name, " has already been declared");
    }
    try vm.global_lex.put(vm.meta, name, .{ .v = Value.empty, .is_const = is_const });
    vm.global_lex_epoch += 1;
}

/// Eval code's `var`/function declaration: into the nearest function
/// environment's dictionary, or the global object.
/// CreateGlobalVarBinding / CreateGlobalFunctionBinding, or the binding
/// in the nearest variable environment; `deletable` is eval code's `D`
/// (its globals are configurable, a script's are not).
fn declareVar(vm: *Vm, frame: *Frame, name: *String, init: ?Value, deletable: bool) Error!void {
    var cur: ?*Env = frame.env;
    while (cur) |e| : (cur = e.parent) {
        if (e.info.is_with) continue;
        if (e.info.is_function) {
            // An existing slot binding of the name: the declaration is a no-op
            // (or the function assignment).
            for (e.info.names, 0..) |n, i| if (n == name) {
                if (init) |v| {
                    vm.heap.writeBarrier(e.cell(), v);
                    e.slots()[i] = v;
                }
                return;
            };
            if (e.extra == null) {
                const o = try vm.objects.create(Value.null_, .ordinary, 0);
                e.extra = &o.header;
            }
            const o: *Object = @ptrCast(@alignCast(e.extra.?));
            if (init) |v| {
                _ = try vm.objects.defineOwn(o, .{ .atom = name }, v, .default);
            } else if ((try vm.objects.getOwn(o, .{ .atom = name })) == null) {
                _ = try vm.objects.defineOwn(o, .{ .atom = name }, Value.undefined_, .default);
            }
            return;
        }
    }
    // Global: CreateGlobalVarBinding / CreateGlobalFunctionBinding.
    const key: Key = .{ .atom = name };
    if (vm.global_lex.contains(name)) return vm.throwSyntaxError("Identifier has already been declared");
    if (init) |v| {
        const existing = try vm.getOwnProperty(vm.global, key);
        if (existing == null or existing.?.attrs.configurable) {
            _ = try vm.defineOwnProperty(vm.global, key, .{ .value = v, .writable = true, .enumerable = true, .configurable = deletable }, true);
        } else {
            _ = try vm.defineOwnProperty(vm.global, key, .{ .value = v }, true);
        }
    } else if (!try vm.hasOwnProperty(vm.global, key)) {
        if (!vm.global.extensible) return vm.throwTypeError("Cannot define global variable");
        _ = try vm.defineOwnProperty(vm.global, key, .{ .value = Value.undefined_, .writable = true, .enumerable = true, .configurable = deletable }, true);
    }
}

/// PerformEval for a direct eval (§19.2.1.1).
fn directEval(vm: *Vm, frame: *Frame, x: Value, strict_caller: bool, in_params: bool) Error!Value {
    if (!x.isString()) return x;
    const pg = profile.enter(vm.heap.prof, "direct eval", false);
    defer pg.leave();
    const src = try vm.utf8(asString(x), vm.meta);
    defer vm.meta.free(src);
    const in_function = frame.func != null;
    const fd: ?*FunctionData = if (frame.func) |f| f.internal(FunctionData) else null;
    const kind: ?bytecode.FunctionKind = if (fd != null and fd.?.code != null) fd.?.code.?.data.kind else null;
    // The enclosing classes' private names, from the environment chain.
    var privates: std.ArrayList([]const u8) = .empty;
    defer {
        for (privates.items) |n| vm.meta.free(n);
        privates.deinit(vm.meta);
    }
    var cur: ?*Env = frame.env;
    while (cur) |e| : (cur = e.parent) {
        for (e.info.names) |n| if (n.latin1()) |bytes| if (bytes.len > 0 and bytes[0] == '#') {
            try privates.append(vm.meta, try vm.meta.dupe(u8, bytes));
        };
    }
    const is_arrow = kind == .arrow or kind == .async_arrow;
    const code = compiler.compile(vm.meta, &vm.heap, &vm.strings, src, .{
        .scratch = vm.compile_scratch,
        .strict = strict_caller,
        .eval_env = frame.env,
        .eval_ctx = .{
            .eval = true,
            .global = !in_function,
            .strict = strict_caller,
            .has_this_function = in_function and !is_arrow,
            .allow_super = fd != null and fd.?.home_object.isObject(),
            .allow_super_call = kind == .derived_constructor,
            .allow_new_target = in_function and !is_arrow,
            .no_arguments = kind == .field_init or kind == .static_block,
            .private_names = privates.items,
        },
        .name = "<eval>",
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return vm.throwSyntaxError(compiler.last_error),
    };
    try evalDeclarationCheck(vm, frame.env, code.data, in_function and !is_arrow, in_params);
    return runScript(vm, code, frame.this, frame.env, frame.func, frame.new_target);
}

/// EvalDeclarationInstantiation's checks (§19.2.1.3 steps 3, 8 and 10),
/// before any of the eval code runs: a var the sloppy eval declares may
/// not sit over a binding between the eval and its variable environment
/// — a lexical one in the variable environment itself (a function's
/// top-level `let`s share its environment here) — nor, for an eval in a
/// parameter expression, over a parameter or the `arguments` a non-arrow
/// function binds beside them; nor over a global lexical declaration;
/// and a global var or function must be definable (CanDeclareGlobalVar /
/// CanDeclareGlobalFunction).
pub fn evalDeclarationCheck(vm: *Vm, env: ?*Env, data: *const bytecode.CodeData, fn_has_arguments: bool, in_params: bool) Error!void {
    if (data.strict or (data.eval_vars.len == 0 and data.eval_funcs.len == 0)) return;
    const lists = [_][]*String{ data.eval_vars, data.eval_funcs };
    var cur: ?*Env = env;
    while (cur) |e| : (cur = e.parent) {
        if (e.info.is_with) continue;
        if (in_params) {
            // The function's own environment is already on the chain
            // (its body's declarations are not instantiated yet); the
            // parameter scope below it is what the eval may not shadow.
            if (e.info.is_function and !e.info.is_params) continue;
            for (e.info.names) |n| for (lists) |names| for (names) |nm| if (nm == n) return throwNamed(vm, .SyntaxError, nm, " has already been declared");
            if (e.info.is_params) {
                if (fn_has_arguments) {
                    const arguments = try vm.strings.atom("arguments");
                    for (lists) |names| for (names) |nm| if (nm == arguments) return throwNamed(vm, .SyntaxError, nm, " has already been declared");
                }
                break;
            }
            continue;
        }
        const var_env = e.info.is_function;
        for (e.info.names, 0..) |n, i| {
            if (var_env and !e.info.lexical[i]) continue;
            for (lists) |names| for (names) |nm| if (nm == n) return throwNamed(vm, .SyntaxError, nm, " has already been declared");
        }
        if (e.info.is_function) break;
    }
    if (cur != null) return;
    // The global object is the variable environment.
    for (lists) |names| for (names) |nm| if (vm.global_lex.contains(nm)) return throwNamed(vm, .SyntaxError, nm, " has already been declared");
    for (data.eval_funcs) |nm| {
        const existing = try vm.getOwnProperty(vm.global, .{ .atom = nm });
        const ok = if (existing) |p| p.attrs.configurable or (!p.attrs.accessor and p.attrs.writable and p.attrs.enumerable) else vm.global.extensible;
        if (!ok) return throwNamed(vm, .TypeError, nm, " cannot be declared");
    }
    for (data.eval_vars) |nm| {
        if (!vm.global.extensible and !try vm.hasOwnProperty(vm.global, .{ .atom = nm })) return throwNamed(vm, .TypeError, nm, " cannot be declared");
    }
}

const interp_cases = [_]struct { src: []const u8, want: f64 }{
    // An assignment whose value reads the local it assigns: the staged
    // expression must not write the local's register early (`e = ok && k(e)`
    // ran axios's prototype walk on `true` forever, 2026-09-28).
    .{ .src = "function k(x) { return x === 7 ? 1 : 0; } function f(e) { e = (1 !== null) && k(e); return e; } f(7)", .want = 1 },
    .{ .src = "function f(e) { e = e ? [e, e + 1][1] : 0; return e; } f(4)", .want = 5 },
    .{ .src = "var x = 3; function f() { x = (x > 1) ? x * 2 : x; return x; } f()", .want = 6 },
    .{ .src = "1 + 2 * 3", .want = 7 },
    .{ .src = "var x = 10; function f(a, b) { return a * b + x; } f(2, 3)", .want = 16 },
    .{ .src = "function mk(n) { return function () { return n += 1; }; } var c = mk(5); c(); c()", .want = 7 },
    .{ .src = "let s = 0; for (let i = 0; i < 100; i++) { if (i % 2) continue; s += i; } s", .want = 2450 },
    .{ .src = "try { throw 5; } catch (e) { e * 2 }", .want = 10 },
    .{ .src = "var o = { a: 1, b: { c: 2 } }; o.a + o.b.c + o['a']", .want = 4 },
    .{ .src = "var a = [1, 2, 3]; a.push(4); a.length + a[3]", .want = 8 },
    .{ .src = "class A { constructor(x) { this.x = x; } get dbl() { return this.x * 2; } } class B extends A { constructor() { super(21); } } new B().dbl", .want = 42 },
    .{ .src = "var r = 0; (function () { try { return 1; } finally { r = 2; } })(); r", .want = 2 },
    .{ .src = "var [p, , q = 9, ...rest] = [1, 2, undefined, 4, 5]; p + q + rest.length", .want = 12 },
    .{ .src = "var {m, n: {k}} = {m: 3, n: {k: 4}}; m + k", .want = 7 },
    .{ .src = "var t = 0; for (var k in {a: 1, b: 2}) t += k.length; t", .want = 2 },
    .{ .src = "var t = 0; for (const v of [3, 4]) t += v; t", .want = 7 },
    .{ .src = "var f = (a, ...r) => a + r.length; f(1, 2, 3)", .want = 3 },
    // The arguments of a spread call sit at the stack top; `call`
    // passes on all but the first, to the same place.
    .{ .src = "function g(a, b, c) { return a * 100 + b * 10 + c; } g.call(null, ...[1, 2, 3])", .want = 123 },
    .{ .src = "function g2(a, b) { return this.k + a + b; } g2.call(...[{ k: 5 }, 1, 2])", .want = 8 },
    .{ .src = "function g3() { return arguments.length; } g3.bind(null, 1).call(null, ...[2, 3])", .want = 3 },
    .{ .src = "'abc'.length + `x${1 + 1}y`.length", .want = 6 },
    .{ .src = "switch (3) { case 1: 10; break; case 3: 30; default: 40 }", .want = 40 },
    .{ .src = "var n = 0; label: for (;;) { for (;;) { n++; if (n > 3) break label; } } n", .want = 4 },
    .{ .src = "typeof undefinedVariable === 'undefined' ? 1 : 0", .want = 1 },
    .{ .src = "(function () { 'use strict'; return this === undefined ? 1 : 0; })()", .want = 1 },
    .{ .src = "var g = 0; function h() { eval('var zz = 7'); return zz; } h()", .want = 7 },
    .{ .src = "class P { #x = 3; static make() { return new P(); } get x() { return this.#x; } } P.make().x", .want = 3 },
    .{ .src = "JSON.parse(JSON.stringify({a: [1, {b: 2}]})).a[1].b + Object.keys({p: 1, q: 2}).length", .want = 4 },
    .{ .src = "[3, 1, 2].sort().map(function (v) { return v * 2; }).join('').length + 'héllo'.toUpperCase().indexOf('L')", .want = 5 },
    .{ .src = "function fa(a, b) { arguments[0] = 9; return a; } fa(1)", .want = 9 },
    .{ .src = "var w = 0; with ({v: 5}) { w = v; } w", .want = 5 },
    .{ .src = "var t = 0; for (let i = 0; i < 3; i++) { t += eval('i'); } t", .want = 3 },
    .{ .src = "function* g(a) { var x = yield a; try { yield x * 2; } finally { a = 100; } return a; } var it = g(1); var r = it.next().value * 10 + it.next(5).value; it.return(7); r", .want = 20 },
    .{ .src = "function* g() { yield* [1, 2]; return 3; } function* d() { const r = yield* g(); yield r; } var sum = 0; for (const v of d()) sum += v; sum", .want = 6 },
    .{ .src = "var out = 0; async function f(v) { const a = await v; return a + (await Promise.resolve(1)); } f(1).then(function (v) { out = v; }); out", .want = 0 },
    .{ .src = "var m = new Map([[1, 'a'], [-0, 'z']]); m.set(NaN, 'n'); var st = new Set([1, 1, 2]); st.add(3); var ks = ''; for (const [k] of m) ks += k; m.delete(1); ks.length + m.size + m.get(0).length + st.size + (st.has(2) ? 1 : 0) + new Set([1, 2]).union(new Set([2, 3])).size", .want = 15 },
    .{ .src = "var p = new Proxy({a: 1}, {get(t, k) { return k === 'b' ? 40 : t[k]; }, has() { return true; }}); var r = Proxy.revocable({}, {}); r.revoke(); var rv = 0; try { r.proxy.x; } catch (e) { rv = e instanceof TypeError ? 1 : 0; } p.a + p.b + ('zz' in p ? 1 : 0) + rv", .want = 43 },
    .{ .src = "var b = 2n ** 64n; var q = -7n / 2n; Number(b >> 60n) + Number(q) + Number(BigInt.asIntN(8, 255n)) + Number(BigInt('0x1f') & 0xfn) + (b > 1.8e19 ? 1 : 0) + (5n == 5 ? 1 : 0) + ((b + 1n).toString(16).length)", .want = 46 },
    .{ .src = "var d = new Date(2026, 8, 25, 10, 30, 15, 250); var u = Date.UTC(2000, 0, 1); d.getDay() + d.getMonth() + (d.toISOString() === '2026-09-25T10:30:15.250Z' ? 1 : 0) + (Date.parse(d.toString()) === d.getTime() - 250 ? 1 : 0) + (u === 946684800000 ? 1 : 0) + (Date.parse('Sat, 01 Jan 2000 00:00:00 GMT') === u ? 1 : 0) + (isNaN(new Date(8.64e15 + 1).getTime()) ? 1 : 0)", .want = 18 },
    .{ .src = "/(?<y>\\d{4})-(?<m>\\d\\d)/u.exec('on 2026-09-25').groups.m * 1 + 'a-b_c'.replace(/[-_]/g, ' ').split(' ').length + ('x'.match(/y/) === null ? 1 : 0)", .want = 13 },
    .{ .src = "var acc = 0; for (const x of [1, 2, 3, 4]) { if (x % 2) continue; acc += x; } outer: for (const a of [1, 2]) for (const c of [10, 20, 30]) { if (c === 20) continue outer; acc += c; } acc", .want = 26 },
    .{ .src = "var ta = new Int16Array([1, -2, 300]); var dv = new DataView(ta.buffer); ta.set([5], 2); Uint8Array.from('abc', c => c.charCodeAt(0)).length + ta[2] + dv.getInt16(2, true) + new Float32Array(ta).reduce((a, b) => a + b) + Atomics.add(ta, 0, 1) + ta[0] + new Uint8Array([200]).toBase64().length + (ta['1.5'] === undefined ? 1 : 0) + new Uint8Array(ta.buffer.transfer()).length + (ta.length === 0 ? 1 : 0)", .want = 25 },
    // The register peepholes keep the operator's order: `x += e` reads the
    // old x before e runs, an initializer that reads its own binding gets
    // the old value (or its TDZ error), `i++` as a statement is ToNumeric.
    .{ .src = "function t() { var x = 1; var y = (x += (x = 3)); var a = 1; var b = (a += a++); var w = 2; w -= w++ + w; var p = 5; var p = [p, 1]; var q = 2; var q = {v: q}; var m = 7; var m = m ? [m] : 0; var s = '5'; s++; var tdz = 0; try { let z = [z]; } catch (e) { tdz = e instanceof ReferenceError ? 1 : 0; } var i = 0; for (var k = 0; k < 3; k++) i++; var u; return x + y + a + b + w + p[0] + p.length + q.v + m[0] + s + tdz + i + k + (u == null ? 1 : 0) + (u != null ? 1 : 0) + (0 == null ? 1 : 0) + (this === undefined ? 0 : 1); } t()", .want = 40 },
    // A read cached on a prototype up the chain sees what a prototype
    // between gains or loses (the entry carries the prototypes' epoch);
    // a dictionary prototype (Array.prototype) and a string's methods are
    // cached too, and see the same changes.
    .{ .src = "(function () { function A() {} A.prototype.f = function () { return 1; }; function B() {} B.prototype = Object.create(A.prototype); var b = new B(); function g(o) { return o.f(); } var r = g(b) + g(b); B.prototype.f = function () { return 20; }; r += g(b); delete B.prototype.f; r += g(b); return r; })()", .want = 23 },
    .{ .src = "(function () { var op = Array.prototype.push; function len(a) { return a.push(1); } var n = len([]) + len([1]); Array.prototype.push = function () { return 100; }; n += len([]); delete Array.prototype.push; Array.prototype.push = function () { return 1000; }; var res = n + len([]); Object.defineProperty(Array.prototype, 'push', { value: op, writable: true, enumerable: false, configurable: true }); return res; })()", .want = 1103 },
    .{ .src = "(function () { var ot = String.prototype.trim; function t(s) { return s.trim().length; } function h(s) { return s.hint; } var r = t(' ab ') + t(' a '); String.prototype.trim = function () { return 'xyzw'; }; r += t(' a '); Object.prototype.hint = 10; r += h('x'); String.prototype.hint = 30; r += h('y'); delete String.prototype.hint; var res = r + h('z') + ('abc'.length); delete Object.prototype.hint; Object.defineProperty(String.prototype, 'trim', { value: ot, writable: true, enumerable: false, configurable: true }); return res; })()", .want = 60 },
    // A global read or write cached on a dictionary global and on the
    // lexical record still sees a deletion, a redefinition as an
    // accessor or as read-only, and a new top-level binding.
    .{ .src = "globalThis.gcA = 1; for (var gci = 0; gci < 40; gci++) globalThis['gcPad' + gci] = gci; function gcR() { return typeof gcA === 'undefined' ? -1 : gcA; } function gcW(v) { gcA = v; } var gcS = gcR() + gcR(); gcW(5); gcS += gcR(); delete globalThis.gcA; gcS += gcR(); Object.defineProperty(globalThis, 'gcA', { get: function () { return 100; }, configurable: true }); gcS += gcR(); Object.defineProperty(globalThis, 'gcA', { value: 7, writable: false, configurable: true }); gcW(9); gcS += gcR(); gcS", .want = 113 },
    // apply's dense-array path, and a hole that reads through the chain.
    .{ .src = "(function () { var h = [1, , 3]; Array.prototype[1] = 70; var r = Math.max.apply(null, [1, 5, 3]) + Math.max.apply(null, h) + String.fromCharCode.apply(null, [104, 105]).length; delete Array.prototype[1]; return r; })()", .want = 77 },
    .{ .src = "let gcL = 2; function gcRL() { return gcL; } function gcWL(v) { gcL = v; } var gcT = gcRL() + gcRL(); gcWL(30); gcT += gcRL(); const gcC = 4; function gcRC() { return gcC; } gcT + gcRC() + gcRC()", .want = 42 },
    .{ .src = "function* gen() { yield 1; yield 2; yield 3; yield 4; } var closed = 0; var src = { next() { return { value: 7, done: false }; }, return() { closed++; return {}; } }; var h = Iterator.prototype.map.call(src, x => x + 1); h.next(); h.return(); gen().map(x => x * 2).filter(x => x > 2).take(2).toArray().length + gen().flatMap(x => [x, x]).drop(5).reduce((a, b) => a + b, 0) + Iterator.from('ab').toArray().length + Iterator.zip([[1, 2], [3]]).toArray().length + Iterator.concat([1], [2, 3]).toArray().length + gen().chunks(3).toArray()[1][0] + closed + (gen().find(x => x === 3) === 3 ? 1 : 0) + (new (class extends Iterator { next() { return { done: true }; } })().toArray().length)", .want = 25 },
};

fn runCases(vm: *Vm) !void {
    for (interp_cases) |c| {
        const code = compiler.compile(std.testing.allocator, &vm.heap, &vm.strings, c.src, .{}) catch |e| {
            std.debug.print("compile failed: {s}: {s}\n", .{ c.src, compiler.last_error });
            return e;
        };
        const v = runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_) catch |e| {
            if (e == error.Exception) {
                const s = vm.toString(vm.exception) catch unreachable;
                const u = try vm.utf8(s, std.testing.allocator);
                defer std.testing.allocator.free(u);
                std.debug.print("threw: {s}: {s}\n", .{ c.src, u });
            }
            return e;
        };
        if (!v.isNumber() or v.asNumber() != c.want) {
            std.debug.print("case: {s}\n", .{c.src});
            try std.testing.expectEqual(c.want, if (v.isNumber()) v.asNumber() else -1);
        }
    }
}

test "interp: arithmetic, calls, closures, exceptions and objects" {
    const region = try std.testing.allocator.alloc(u8, 8 << 20);
    defer std.testing.allocator.free(region);
    const vm = try std.testing.allocator.create(Vm);
    defer std.testing.allocator.destroy(vm);
    try vm.init(region, std.testing.allocator);
    defer vm.deinit();
    try runCases(vm);
}

test "interp: a second realm has its own globals and intrinsics, and calls switch realms" {
    const region = try std.testing.allocator.alloc(u8, 8 << 20);
    defer std.testing.allocator.free(region);
    const vm = try std.testing.allocator.create(Vm);
    defer std.testing.allocator.destroy(vm);
    try vm.init(region, std.testing.allocator);
    defer vm.deinit();
    const a = vm.realm;
    const b = try vm.createRealm();
    try std.testing.expect(vm.realm == b);
    // In B: a global, a prototype change, a function that makes an array.
    _ = try evalIn(vm, "globalThis.marker = 5; Object.prototype.z = 2; globalThis.mk = function () { return [1, 2]; }; 0");
    const b_global = vm.global;
    vm.switchRealm(a);
    try std.testing.expect(vm.global != b_global);
    try vm.defineValue(vm.global, "B", b_global.asValue(), .default);
    // A sees neither B's global nor its prototype change; B's function
    // runs in B and its array has B's Array.prototype.
    const v = try evalIn(vm,
        \\var r = 0;
        \\if (typeof marker === 'undefined') r += 1;
        \\if (({}).z === undefined) r += 10;
        \\if (B.marker === 5 && B.Object.prototype.z === 2) r += 100;
        \\var arr = B.mk();
        \\if (Array.isArray(arr) && !(arr instanceof Array) && Object.getPrototypeOf(arr) === B.Array.prototype) r += 1000;
        \\if (B.Object !== Object && B.Array.isArray([]) === true) r += 10000;
        \\r
    );
    try std.testing.expectEqual(@as(f64, 11111), v.asNumber());
    // After the calls, A is current again and its own globals answer.
    try std.testing.expect(vm.realm == a);
    try std.testing.expect(vm.heap.collections >= 0);
    vm.heap.collect();
    const again = try evalIn(vm, "B.mk().length + (typeof marker === 'undefined' ? 10 : 0)");
    try std.testing.expectEqual(@as(f64, 12), again.asNumber());
}

test "interp: a script's text compiled again is a copy of its first code, in any realm" {
    const gpa = std.testing.allocator;
    const region = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(region);
    const vm = try gpa.create(Vm);
    defer gpa.destroy(vm);
    try vm.init(region, gpa);
    defer vm.deinit();
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    // Past the cache's floor, then: a counter of runs, a template site, a
    // function compiled on its first call.
    try src.appendSlice(gpa, "/*");
    try src.appendNTimes(gpa, 'x', compiler.CodeCache.min_bytes);
    try src.appendSlice(gpa, "*/\n" ++
        \\var runs = (typeof runs === 'number' ? runs : 0) + 1;
        \\function tag(s) { return s; }
        \\function site() { return tag`a${runs}b`; }
        \\var first = typeof first === 'object' ? first : site();
        \\var fresh = site() !== first;
        \\function lazy(x) { return x * 2; }
        \\var r = runs * 1000 + (fresh ? 100 : 0) + lazy(21);
        \\r
    );
    const Run = struct {
        fn go(v: *Vm, text: []const u8) !struct { code: *bytecode.Code, r: f64 } {
            const code = try compiler.compile(v.meta, &v.heap, &v.strings, text, .{ .name = "cached.js", .cache = &v.code_cache });
            const got = try runScript(v, code, v.global.asValue(), null, null, Value.undefined_);
            return .{ .code = code, .r = got.asNumber() };
        }
    };
    const a = vm.realm;
    const one = try Run.go(vm, src.items);
    try std.testing.expectEqual(@as(f64, 1042), one.r);
    try std.testing.expectEqual(@as(usize, 1), vm.code_cache.misses);
    // Again in the same realm: a copy, not the first code; its template
    // site is new (each parse of a script makes its sites anew), and
    // `lazy` comes already compiled.
    const two = try Run.go(vm, src.items);
    try std.testing.expect(two.code != one.code);
    try std.testing.expectEqual(@as(f64, 2142), two.r);
    try std.testing.expectEqual(@as(usize, 1), vm.code_cache.hits);
    // In another realm: a copy too, its own globals and template objects.
    const b = try vm.createRealm();
    const three = try Run.go(vm, src.items);
    try std.testing.expect(three.code != one.code and three.code != two.code);
    try std.testing.expectEqual(@as(f64, 1042), three.r);
    const b_global = vm.global;
    vm.switchRealm(a);
    try vm.defineValue(vm.global, "B", b_global.asValue(), .default);
    const cross = try evalIn(vm, "(B.first !== first && B.runs === 1 && runs === 2) ? 1 : 0");
    try std.testing.expectEqual(@as(f64, 1), cross.asNumber());
    try std.testing.expectEqual(@as(usize, 2), vm.code_cache.hits);
    // A byte different: compiled afresh. And the cache keeps its code
    // through a collection.
    src.items[5] = 'y';
    const four = try Run.go(vm, src.items);
    try std.testing.expectEqual(@as(f64, 3142), four.r);
    try std.testing.expectEqual(@as(usize, 2), vm.code_cache.misses);
    vm.heap.collect();
    vm.switchRealm(b);
    src.items[5] = 'x';
    const five = try Run.go(vm, src.items);
    try std.testing.expectEqual(@as(f64, 2142), five.r);
    try std.testing.expectEqual(@as(usize, 3), vm.code_cache.hits);
}

fn evalIn(vm: *Vm, src: []const u8) !Value {
    const code = compiler.compile(std.testing.allocator, &vm.heap, &vm.strings, src, .{}) catch |e| {
        std.debug.print("compile failed: {s}: {s}\n", .{ src, compiler.last_error });
        return e;
    };
    return runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_) catch |e| {
        if (e == error.Exception) {
            const s = vm.toString(vm.exception) catch unreachable;
            const u = try vm.utf8(s, std.testing.allocator);
            defer std.testing.allocator.free(u);
            std.debug.print("threw: {s}\n", .{u});
        }
        return e;
    };
}

test "interp: the same cases collecting at every safe point" {
    const region = try std.testing.allocator.alloc(u8, 8 << 20);
    defer std.testing.allocator.free(region);
    const vm = try std.testing.allocator.create(Vm);
    defer std.testing.allocator.destroy(vm);
    try vm.init(region, std.testing.allocator);
    defer vm.deinit();
    vm.heap.stress = true;
    try runCases(vm);
    try std.testing.expect(vm.heap.collections > 10);
}

/// `head`, then `link` n times (with the link's number for `{d}`, as
/// often as it says), then `tail`.
fn depthChain(a: std.mem.Allocator, comptime head: []const u8, comptime link: []const u8, n: usize, comptime tail: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, head);
    for (0..n) |i| {
        var buf: [96]u8 = undefined;
        const args = .{i} ** std.mem.count(u8, link, "{d}");
        try out.appendSlice(a, try std.fmt.bufPrint(&buf, link, args));
    }
    try out.appendSlice(a, tail);
    return out.toOwnedSlice(a);
}

/// `open` n times, `mid`, `close` n times, `tail`.
fn depthNest(a: std.mem.Allocator, open: []const u8, mid: []const u8, close: []const u8, n: usize, tail: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (0..n) |_| try out.appendSlice(a, open);
    try out.appendSlice(a, mid);
    for (0..n) |_| try out.appendSlice(a, close);
    try out.appendSlice(a, tail);
    return out.toOwnedSlice(a);
}

const DepthCase = struct { src: []u8, want: f64 };

fn depthCases(err: *?anyerror) void {
    depthCasesInner() catch |e| {
        err.* = e;
    };
}

fn depthCasesInner() !void {
    const gpa = std.testing.allocator;
    const region = try gpa.alloc(u8, 64 << 20);
    defer gpa.free(region);
    const vm = try gpa.create(Vm);
    defer gpa.destroy(vm);
    try vm.init(region, gpa);
    defer vm.deinit();
    // A floor 384 KB below here: chains of any length fit in it, for they
    // cost no stack per link (reCAPTCHA's bundle, 2026-12-17: its `a?b:
    // c?…` and `else if` chains were refused at 160 links).
    vm.heap.stack_lo = @frameAddress() - (384 << 10);
    const n = 20000;
    const chains = [_]DepthCase{
        .{ .src = try depthChain(gpa, "var a = 19990; (", "a == {d} ? {d} : ", n, "-1)"), .want = 19990 },
        .{ .src = try depthChain(gpa, "var a = 19990, r; ", "if (a == {d}) r = {d}; else ", n, "r = -1; r"), .want = 19990 },
        .{ .src = try depthChain(gpa, "var s = ''", " + 'x{d}'", n, "; s.length"), .want = 108890 },
        .{ .src = try depthChain(gpa, "var x = 1; x", " + x * {d}", n, ""), .want = 1 + 19999.0 * 20000.0 / 2.0 },
        .{ .src = try depthChain(gpa, "1", " && {d} + 1", n, ""), .want = 20000 },
        .{ .src = try depthChain(gpa, "0", " || 0 * {d}", n, " || 7"), .want = 7 },
        .{ .src = try depthChain(gpa, "(function () { var a = 5; return (", "a == {d} ? {d} : ", n, "-1); })()"), .want = 5 },
        .{ .src = try depthChain(gpa, "(", "{d}, ", n, "3)"), .want = 3 },
    };
    defer for (chains) |c| gpa.free(c.src);
    for (chains) |c| try std.testing.expectEqual(c.want, (try evalIn(vm, c.src)).asNumber());

    // Real nesting goes as deep as the stack allows: 1,000 parentheses,
    // arrays, calls and blocks, far past the old count of 160, under a
    // floor 15 MB down (this thread has 16 MB: a Debug build's frames
    // are several times the page's ReleaseSafe ones).
    vm.heap.stack_lo = @frameAddress() - (15 << 20);
    const nests = [_]DepthCase{
        .{ .src = try depthNest(gpa, "(", "1", ")", 1000, ""), .want = 1 },
        .{ .src = try depthNest(gpa, "[", "", "]", 1000, ".length"), .want = 1 },
        .{ .src = try depthNest(gpa, "Math.abs(", "-2", ")", 1000, ""), .want = 2 },
        .{ .src = try depthNest(gpa, "{", "var q = 4;", "}", 1000, "q"), .want = 4 },
        .{ .src = try depthNest(gpa, "(function () { return ", "6", "; })()", 300, ""), .want = 6 },
    };
    defer for (nests) |c| gpa.free(c.src);
    for (nests) |c| try std.testing.expectEqual(c.want, (try evalIn(vm, c.src)).asNumber());

    // Deeper than the stack: a SyntaxError (JSON's and RegExp's own
    // errors at run time), never a stack overflow.
    vm.heap.stack_lo = @frameAddress() - (2 << 20);
    const too = 200000;
    const fails = [_][]u8{
        try depthNest(gpa, "(", "1", ")", too, ""),
        try depthNest(gpa, "[", "", "]", too, ""),
        try depthNest(gpa, "f(", "1", ")", too, ""),
        try depthNest(gpa, "{", "", "}", too, ""),
        try depthNest(gpa, "!", "1", "", too, ""),
        try depthNest(gpa, "new ", "X", "", too, ""),
        try depthNest(gpa, "", "o", ".a", too, ""),
        try depthNest(gpa, "x = ", "1", "", too, ""),
        try depthNest(gpa, "(", "/a/", ")", too, ""),
    };
    defer for (fails) |s| gpa.free(s);
    for (fails) |src| {
        try std.testing.expectError(error.SyntaxError, compiler.compile(gpa, &vm.heap, &vm.strings, src, .{}));
        try std.testing.expectEqualStrings("too much nesting", compiler.last_error);
    }
    const groups = try depthNest(gpa, "(", "a", ")", too, "");
    defer gpa.free(groups);
    // A regular expression literal's groups, checked as the parse meets it.
    const literal = try std.mem.concat(gpa, u8, &.{ "/", groups, "/" });
    defer gpa.free(literal);
    try std.testing.expectError(error.SyntaxError, compiler.compile(gpa, &vm.heap, &vm.strings, literal, .{}));
    try std.testing.expectEqualStrings("too much nesting", compiler.last_error);
    const arr = try depthNest(gpa, "[", "", "]", too, "");
    defer gpa.free(arr);
    const runtime = try std.mem.concat(gpa, u8, &.{ "var r = 0; try { JSON.parse('", arr, "'); } catch (e) { r += e instanceof RangeError ? 1 : 0; } try { new RegExp('", groups, "'); } catch (e) { r += e instanceof SyntaxError ? 10 : 0; } var a = []; for (var i = 0; i < 200000; i++) a = [a]; try { JSON.stringify(a); } catch (e) { r += e instanceof RangeError ? 100 : 0; } r" });
    defer gpa.free(runtime);
    try std.testing.expectEqual(@as(f64, 111), (try evalIn(vm, runtime)).asNumber());
}

test "interp: chains of any length, nesting as deep as the stack, a clean error past it" {
    var err: ?anyerror = null;
    const t = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, depthCases, .{&err});
    t.join();
    if (err) |e| return e;
}

test "interp: the date forms pages send parse as the big engines read them" {
    const gpa = std.testing.allocator;
    const region = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(region);
    const vm = try gpa.create(Vm);
    defer gpa.destroy(vm);
    try vm.init(region, gpa);
    defer vm.deinit();
    // Each form against the instant it names; a miss throws, naming it.
    // Local time is UTC here.
    const v = try evalIn(vm,
        \\var u = Date.UTC(2026, 11, 17, 16, 28, 2, 402), s = Date.UTC(2026, 11, 17, 16, 28, 2), day = Date.UTC(2026, 11, 17);
        \\var cases = [
        \\  ['2026-12-17T16:28:02.402Z', u], ['2026-12-17T16:28:02.4Z', u - 2], ['2026-12-17T16:28:02.40Z', u - 2],
        \\  ['2026-12-17T16:28:02.402000+00:00', u], ['2026-12-17T16:28:02.402000+0000', u], ['2026-12-17T16:28:02.402999999Z', u],
        \\  ['2026-12-17T16:28:02Z', s], ['2026-12-17T17:28:02+01:00', s], ['2026-12-17T17:28:02+0100', s], ['2026-12-17T17:28:02+01', s],
        \\  ['2026-12-17T08:28:02.402000-0800', u], ['2026-12-17T16:28:02', s], ['2026-12-17', day], ['2026-12', Date.UTC(2026, 11, 1)],
        \\  ['2026', Date.UTC(2026, 0, 1)], ['+002026-12-17T16:28:02Z', s], ['2026-12-17 16:28:02', s], ['2026-12-17 16:28:02Z', s],
        \\  ['2026-12-17 16:28:02 UTC', s], ['2026-12-17 17:28:02 GMT+0100', s], ['2026/12/17', day], ['2026/12/17 16:28:02', s],
        \\  ['12/17/2026', day], ['12/17/2026 16:28:02', s], ['Dec 17, 2026 16:28:02 GMT', s], ['Thu, 17 Dec 2026 16:28:02 GMT', s],
        \\  ['Thu, 17 Dec 2026 17:28:02 +0100', s], ['17 Dec 2026', day], ['December 17, 2026', day],
        \\  ['Thu Dec 17 2026 16:28:02 GMT+0000 (Coordinated Universal Time)', s],
        \\];
        \\var bad = ['2026-13-01', '2026-02-30', '2026-12-17T25:00:00Z', '2026-12-17T16:28:02+0', 'not a date', '2026-12-17T16:28:02.Z', '2026/12-17'];
        \\var miss = [];
        \\for (var c of cases) if (Date.parse(c[0]) !== c[1]) miss.push(c[0] + ' -> ' + Date.parse(c[0]));
        \\for (var b of bad) if (!isNaN(Date.parse(b))) miss.push(b + ' parsed');
        \\if (miss.length) throw new Error(miss.join('; '));
        \\miss.length
    );
    try std.testing.expectEqual(@as(f64, 0), v.asNumber());
}

// Functions that wait for their first call (`compileLazy`): each case's
// functions are declared, not called on the spot, so the parser drops
// their bodies and the first call compiles them from the source.
const lazy_cases = [_]struct { src: []const u8, want: f64 }{
    // A closure over a block scope's binding, made in a loop.
    .{ .src = "function mk() { var fs = []; for (let i = 0; i < 3; i++) { let j = i * 10; fs.push(function () { return i + j; }); } return fs; } var fs = mk(); fs[0]() + fs[1]() + fs[2]()", .want = 33 },
    // A default parameter's own scope sees earlier parameters, not the body's vars.
    .{ .src = "var x = 'outer'; function f(a, b = function () { return a + x.length; }) { var x = 100; return b(); } f(1)", .want = 6 },
    // `arguments`, mapped in sloppy code, and an arrow's is its function's.
    .{ .src = "function f(a) { var g = () => arguments[1]; a = 5; return arguments[0] + g(); } f(1, 2)", .want = 7 },
    // A direct eval reaches the function's own and its outer locals.
    .{ .src = "function outer() { var o = 4; function inner(k) { var v = 3; return eval('o * v + k'); } return inner(2); } outer()", .want = 14 },
    // Generators and async functions, compiled on their first call.
    .{ .src = "function* g(n) { for (let i = 0; i < n; i++) yield i; } var s = 0; for (const v of g(5)) s += v; s", .want = 10 },
    .{ .src = "var got = 0; async function a(v) { return (await v) + 1; } function run() { a(41).then(function (v) { got = v; }); } run(); got", .want = 0 },
    // Class fields, private names and methods; `super` and `new.target`.
    .{ .src = "class A { #p = 2; static s = 5; m() { return this.#p; } } class B extends A { m() { return super.m() * 10; } static k() { return B.s; } } function use() { return new B().m() + B.k(); } use()", .want = 25 },
    .{ .src = "function F() { return new.target === F ? 1 : 0; } function call() { return new F() instanceof F ? 1 + F() : 0; } call()", .want = 1 },
    .{ .src = "var o = { base() { return 3; } }; var p = { __proto__: o, f() { var h = () => super.base(); return h() * 2; } }; function go() { return p.f(); } go()", .want = 6 },
    // A function's text is its source, whether or not it ever ran.
    .{ .src = "function never(a, b) { return a + /* note */ b; } function once() { return 1; } once(); (never.toString() === 'function never(a, b) { return a + /* note */ b; }' ? 1 : 0) + (once.toString() === 'function once() { return 1; }' ? 1 : 0)", .want = 2 },
    // Hoisting in a lazily compiled body: a var assigned before its
    // declaration, a function declared in a block (Annex B).
    .{ .src = "function h() { if (true) { function later() { return 7; } } r = later(); var r; return r + later(); } h()", .want = 14 },
    // Nested lazy functions, each compiled when it is first called.
    .{ .src = "function a() { function b() { function c() { return 3; } return c() + 1; } return b() + 1; } a() + a()", .want = 10 },
    // A `with` in a lazily compiled body sees the outer binding it does not shadow.
    .{ .src = "function wf() { var q = 2; function in_() { with ({ z: 5 }) { return z * q; } } return in_(); } wf()", .want = 10 },
};

test "interp: functions compiled on their first call behave as if compiled with their script" {
    const region = try std.testing.allocator.alloc(u8, 8 << 20);
    defer std.testing.allocator.free(region);
    const vm = try std.testing.allocator.create(Vm);
    defer std.testing.allocator.destroy(vm);
    try vm.init(region, std.testing.allocator);
    defer vm.deinit();
    for (lazy_cases) |c| {
        const v = try evalIn(vm, c.src);
        if (!v.isNumber() or v.asNumber() != c.want) {
            std.debug.print("case: {s}\n", .{c.src});
            try std.testing.expectEqual(c.want, if (v.isNumber()) v.asNumber() else -1);
        }
    }
    // An early error inside a body that would compile later is still the
    // script's SyntaxError at load.
    const bad = [_][]const u8{
        "var ran = 1; function later() { let a; let a; }",
        "var ran = 1; function later() { 'use strict'; with ({}) {} }",
        "var ran = 1; function later() { return function () { break; }; }",
        "var ran = 1; function later() { class C { m() { this.#nope; } } }",
        "var ran = 1; function* later() { function* inner(a = yield) {} }",
        "var ran = 1; var o = { later() { return 1 +; } };",
    };
    for (bad) |src| {
        if (compiler.compile(std.testing.allocator, &vm.heap, &vm.strings, src, .{})) |_| {
            std.debug.print("compiled, wanted a SyntaxError: {s}\n", .{src});
            return error.TestUnexpectedResult;
        } else |e| try std.testing.expectEqual(error.SyntaxError, e);
    }
}

test "interp: a script refused memory leaves its cells to the next collection, over a reserve" {
    const ta = std.testing.allocator;
    const commit = @import("../commit.zig");
    const heapalloc = @import("../heapalloc.zig");
    commit.host.clear();
    defer commit.host.clear();
    const cells = 64 << 20;
    const mem = try ta.alignedAlloc(u8, .fromByteUnits(commit.page), cells);
    defer ta.free(mem);
    var bits: [commit.Region.bitsFor(cells)]u64 = undefined;
    var reg = commit.Region.init(mem, &bits, &commit.host.ops);
    const meta_buf = try ta.alignedAlloc(u8, .fromByteUnits(commit.page), 32 << 20);
    defer ta.free(meta_buf);
    var meta = heapalloc.Allocator.init(meta_buf);
    const vm = try ta.create(Vm);
    defer ta.destroy(vm);
    try vm.initWith(mem, meta.allocator(), .{ .stack_values = 1 << 16, .max_frames = 4000, .backing = &reg });
    defer vm.deinit();
    vm.heap.stack_hi = @frameAddress();
    // The page's account, as the host stand-in's limit: 24 MB.
    commit.host.limit = 24 << 20;
    const src = "function f(){ var keep = []; for (;;) keep.push(new Array(65536).fill(1.5)); } f();";
    const code = try compiler.compile(vm.meta, &vm.heap, &vm.strings, src, .{ .name = "hungry" });
    try std.testing.expectError(error.OutOfMemory, runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_));
    // Refused by the account (a commit), not by the region's end.
    try std.testing.expect(reg.last_refusal != null and vm.heap.collect_owed);
    try std.testing.expectEqual(@as(usize, 0), vm.frames.items.len);
    vm.heap.recover();
    try std.testing.expect(vm.heap.live_bytes < 1 << 20 and reg.committed < 4 << 20);
    try std.testing.expectEqual(commit.host.committed, reg.committed);
    // And the engine goes on.
    const ok = try compiler.compile(vm.meta, &vm.heap, &vm.strings, "var x = [1, 2, 3].length;", .{ .name = "after" });
    _ = try runScript(vm, ok, vm.global.asValue(), null, null, Value.undefined_);
}
