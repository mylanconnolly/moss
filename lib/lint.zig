//! The msh lint: what the interpreter would only say when a line runs,
//! said before it runs. One library for every place msh is checked: the
//! host tool (tools/mshlint.zig), the language server (tools/mshls.zig)
//! and the Editor (through its checker's domain, user/mshcheck.zig).
//!
//! It reads a text with mshl's own parser (`mshl.parseSpans`: the
//! interpreter's reading, with where every node came from), never with a
//! second grammar, so what it says is about the program the interpreter
//! would run. A text that does not parse gets the parser's refusals
//! (`mshl.check`) and nothing else: the deeper rules need a whole program.
//!
//! The rules, each by its stable name (`Rule`). An error is what fails
//! where the line runs; a warning is what runs but probably not as meant.
//! A rule that cannot be sure says nothing: a false problem costs more
//! than a missed one.
//!
//!   syntax            what the parser refuses, by its own words: among
//!                     them a record key twice, a shapeless `match` that is
//!                     not exhaustive, a chained comparison (error)
//!   unbound           `$x` with no `let x`, parameter, `for x`, pattern or
//!                     implicit name in any enclosing scope (error)
//!   used-before-let   `$x` before its `let` in the same scope, outer one
//!                     aside (error)
//!   unused            a `let` or a parameter inside a function that
//!                     nothing reads; a name starting with `_` is meant
//!                     unused; the file's top level is a module's exports
//!                     (warning)
//!   arity             a call of the file's own `def` with another number
//!                     of arguments, or of a verb of the language against
//!                     its signature (error)
//!   input-twice       a verb that takes its one value from the pipe or as
//!                     an argument, given both (error)
//!   argument-kind     a literal that cannot be the verb's parameter: text
//!                     for a count, a value for a function (error)
//!   no-such-word      `return`, `break`, `continue` (error)
//!   shadows-builtin   a `def` named as a verb of the language (warning)
//!   lazy-effect       `map`/`filter`/`skip-while` whose block does
//!                     something, before a stage that stops early (warning)
//!   endless-range     `range N` asked for whole (warning)
//!   let-shape         `let x: int = "hi"`: a literal against a primitive
//!                     shape (error)
//!   unreachable-arm   a match arm an earlier arm always takes first (error)
//!   match-uncovered   `match v: S { ... }` whose arms do not cover S, when
//!                     S names no `$shape` (error)
//!   duplicate-key     a key twice in a record pattern or a record shape
//!                     (warning; in a record literal it is the parser's
//!                     refusal)
//!   too-deep          the walk stopped: the program nests deeper than the
//!                     lint follows (warning)
//!
//! Bounded: the parse is `check`'s (nesting and tokens), the walk follows
//! at most `max_walk` levels, at most `Options.max` problems are kept, and
//! everything is made in the arena the caller hands in. Freestanding: a
//! module a file `use`s is read only through `Options.modules`, which the
//! host tool sets to read the disk; in moss nothing is read.
//!
//! The data types need no interpreter; the analysis is `For(mshl)`, made
//! for whichever copy of the interpreter the caller has (lib/lib.zig's,
//! or the host tools' module), since a file may belong to one module only.

const std = @import("std");
/// The completion library, whose implicit names the lint shares: the host
/// tools take it from here, so that complete.zig is in one module of
/// theirs (lib/lib.zig has its own).
pub const complete = @import("complete.zig");

pub const Error = error{OutOfMemory};

pub const Severity = enum(u8) { err = 0, warn = 1 };

pub const Rule = enum {
    syntax,
    unbound,
    @"used-before-let",
    unused,
    arity,
    @"input-twice",
    @"argument-kind",
    @"no-such-word",
    @"shadows-builtin",
    @"lazy-effect",
    @"endless-range",
    @"let-shape",
    @"unreachable-arm",
    @"match-uncovered",
    @"duplicate-key",
    @"too-deep",

    pub fn name(r: Rule) []const u8 {
        return @tagName(r);
    }
};

/// One problem: bytes `start..end` of the text, how bad, which rule, and
/// one sentence.
pub const Problem = struct {
    start: usize,
    end: usize,
    severity: Severity,
    rule: Rule,
    msg: []const u8,
};

/// As many as the Editor is shown (`mshl.max_problems`).
pub const max_problems = 64;

/// How deep the walk follows a program. The parser bounds what nests by
/// brackets (`mshl.max_nesting`), but a chain of operators or of fields
/// (`1 + 1 + ...`, `$a.b.c...`) nests in the tree without a bracket; the
/// walk stops there rather than follow it off the stack.
pub const max_walk = 256;

/// How a module a file `use`s is read: `from` is the file being linted,
/// `module` what was written after `use`. Null: not found.
pub const Modules = struct {
    ctx: ?*anyopaque = null,
    load: *const fn (ctx: ?*anyopaque, a: std.mem.Allocator, from: []const u8, module: []const u8) ?[]const u8,
};

pub const Options = struct {
    /// The file's own path: where a module it uses is looked for from.
    path: []const u8 = "",
    modules: ?Modules = null,
    max: usize = max_problems,
};

/// Stages that stop before the end of what they are given.
pub const stoppers = [_][]const u8{ "first", "find", "any", "all", "take-while" };
/// Stages that hand items on one at a time, as `map` does: a stage that
/// stops, after one of these, still stops the `map`.
pub const passers = [_][]const u8{ "map", "filter", "where", "skip-while", "chunk", "uniq" };
/// Stages that run a block for each item they are asked for.
pub const block_stages = [_][]const u8{ "map", "filter", "skip-while" };
/// The system's commands that change something outside the program.
pub const effect_names = [_][]const u8{
    "write",     "append",     "save",        "rm",            "mkdir",    "mv",     "ln",
    "send",      "udp-send",   "close",       "note",          "sync",     "start",  "stop",
    "run",       "install",    "notify",      "share",         "unshare",  "passwd", "update",
    "wifi-join", "wifi-leave", "wifi-forget", "net-configure", "dispatch",
};
/// Words of other languages that msh, by decision, does not have.
pub const no_such = [_][]const u8{ "return", "break", "continue" };

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// The names a block argument or a function gets without declaring them,
/// and those bound for a whole script by whatever runs it: the one list
/// completion has (lib/complete.zig).
const implicit_names = namesOf(&complete.implicit_names);
const script_names = namesOf(&complete.script_names);
fn namesOf(comptime list: []const complete.Implicit) [list.len][]const u8 {
    var out: [list.len][]const u8 = undefined;
    for (list, 0..) |i, k| out[k] = i.name;
    return out;
}

/// The deepest stack frame the walk reached (host tests measure what the
/// walk's bound costs with it).
pub var low_frame: usize = std.math.maxInt(usize);

pub fn For(comptime mshl: type) type {
    return struct {
        const Node = mshl.Node;
        const Pattern = mshl.Pattern;
        const Shape = mshl.Shape;
        const Value = mshl.Value;
        const Span = mshl.SrcSpan;

        pub const Kind = enum { let, def, param, for_, pattern, implicit };

        pub const Binding = struct {
            name: []const u8,
            kind: Kind,
            /// Where the statement that first binds the name starts and
            /// ends (hover's text, a symbol's range).
            at: u32 = 0,
            stmt_end: u32 = 0,
            /// The name itself, at the first binding (go-to-definition
            /// lands here; nothing, for an implicit name).
            name_start: u32 = 0,
            name_end: u32 = 0,
            /// The first place in the scope after which the name is bound
            /// for sure: the end of a `let` (its value is read before the
            /// name is bound), the start of anything else.
            ready: u32 = 0,
            uses: u32 = 0,
            /// How many times the scope binds the name: a call is judged
            /// against a `def` only when nothing else could be called.
            times: u32 = 1,
            /// The statement of the first binding.
            node: ?*const Node = null,
        };

        pub const Scope = struct {
            parent: ?*Scope,
            /// The file's top level: a module's exports, never "unused".
            file_level: bool,
            /// The bytes the scope covers (a function; the whole file).
            start: u32 = 0,
            end: u32 = 0,
            names: std.ArrayList(Binding) = .empty,

            pub fn find(s: *Scope, n: []const u8) ?*Binding {
                for (s.names.items) |*b| if (std.mem.eql(u8, b.name, n)) return b;
                return null;
            }

            /// The binding a name resolves to from this scope.
            pub fn resolve(s: *Scope, n: []const u8) ?*Binding {
                var cur: ?*Scope = s;
                while (cur) |sc| : (cur = sc.parent) if (sc.find(n)) |b| return b;
                return null;
            }
        };

        /// A reference resolved to its binding.
        pub const Ref = struct { start: u32, end: u32, binding: *Binding };

        /// What the lint knows about a text: its problems, its scopes with
        /// their bindings, and every reference resolved. All of it is in
        /// the allocator handed to `analyze`.
        pub const Analysis = struct {
            src: []const u8,
            problems: []Problem,
            scopes: []*Scope,
            refs: []Ref,
            /// The text parsed (the scopes are known); false when only the
            /// parser's refusals are.
            parsed: bool,

            /// The reference under a byte offset, if any.
            pub fn refAt(an: *const Analysis, at: u32) ?*Binding {
                for (an.refs) |r| if (at >= r.start and at < r.end) return r.binding;
                return null;
            }

            /// The binding whose defining name is under a byte offset.
            pub fn bindingAt(an: *const Analysis, at: u32) ?*Binding {
                for (an.scopes) |s| for (s.names.items) |*b| {
                    if (b.kind != .implicit and at >= b.name_start and at < b.name_end) return b;
                };
                return null;
            }

            /// The innermost scope containing a byte offset.
            pub fn scopeAt(an: *const Analysis, at: u32) *Scope {
                var best = an.scopes[0];
                for (an.scopes) |s| {
                    if (at >= s.start and at <= s.end and s.end - s.start <= best.end - best.start) best = s;
                }
                return best;
            }

            /// The names visible at a byte offset, innermost first, each once.
            pub fn visible(an: *const Analysis, a: std.mem.Allocator, at: u32) Error![]*Binding {
                var out: std.ArrayList(*Binding) = .empty;
                var cur: ?*Scope = an.scopeAt(at);
                while (cur) |s| : (cur = s.parent) {
                    names: for (s.names.items) |*b| {
                        for (out.items) |seen| if (std.mem.eql(u8, seen.name, b.name)) continue :names;
                        try out.append(a, b);
                    }
                }
                return out.items;
            }
        };

        const Linter = struct {
            a: std.mem.Allocator,
            src: []const u8,
            opts: Options,
            spans: *const mshl.Spans,
            problems: std.ArrayList(Problem) = .empty,
            scopes: std.ArrayList(*Scope) = .empty,
            refs: std.ArrayList(Ref) = .empty,
            /// The nodes from the top statement down to the one being
            /// checked (what a pipeline is handed to).
            path: std.ArrayList(*const Node) = .empty,
            said_deep: bool = false,

            fn report(l: *Linter, sp: Span, sev: Severity, rule: Rule, comptime fmt: []const u8, args: anytype) Error!void {
                if (l.problems.items.len >= l.opts.max) return;
                try l.problems.append(l.a, .{
                    .start = sp.start,
                    .end = sp.end,
                    .severity = sev,
                    .rule = rule,
                    .msg = try std.fmt.allocPrint(l.a, fmt, args),
                });
            }

            fn tooDeep(l: *Linter, n: *const Node) Error!void {
                if (l.said_deep) return;
                l.said_deep = true;
                try l.report(l.spanOf(n), .warn, .@"too-deep", "the deeper checks stopped here: this nests more than {d} deep", .{max_walk});
            }

            // ------------------------------------------------- places

            /// Where a slice of the source is in it; null when it is not
            /// one (a string the parser made, with its escapes read).
            fn off(l: *const Linter, s: []const u8) ?u32 {
                const base = @intFromPtr(l.src.ptr);
                const p = @intFromPtr(s.ptr);
                if (p < base or p + s.len > base + l.src.len) return null;
                return @intCast(p - base);
            }

            fn spanOf(l: *const Linter, n: *const anyopaque) Span {
                return l.spans.get(n) orelse .{ .start = 0, .end = 0 };
            }

            /// A name's own bytes.
            fn nameSpan(l: *const Linter, s: []const u8) Span {
                const o = l.off(s) orelse return .{ .start = 0, .end = 0 };
                return .{ .start = o, .end = o + @as(u32, @intCast(s.len)) };
            }

            /// `$name`: the name and its dollar sign.
            fn varSpan(l: *const Linter, s: []const u8) Span {
                const o = l.off(s) orelse return .{ .start = 0, .end = 0 };
                return .{ .start = o -| 1, .end = o + @as(u32, @intCast(s.len)) };
            }

            fn text(l: *const Linter, sp: Span) []const u8 {
                return l.src[@min(sp.start, l.src.len)..@min(sp.end, l.src.len)];
            }

            // ------------------------------------------------- scopes

            fn newScope(l: *Linter, parent: ?*Scope, file_level: bool, sp: Span) Error!*Scope {
                const s = try l.a.create(Scope);
                s.* = .{ .parent = parent, .file_level = file_level, .start = sp.start, .end = sp.end };
                try l.scopes.append(l.a, s);
                return s;
            }

            /// Bind `n` in `s`: `stmt` is the statement that binds it (its
            /// span, for hover), `name` the name's bytes in the source.
            fn add(l: *Linter, s: *Scope, n: []const u8, kind: Kind, stmt: ?*const Node, name: ?[]const u8) Error!void {
                const ns: Span = if (name) |x| l.nameSpan(x) else .{ .start = 0, .end = 0 };
                const ss: Span = if (stmt) |x| l.spanOf(x) else ns;
                const ready: u32 = if (kind == .let) ss.end else if (kind == .implicit or kind == .param) 0 else ss.start;
                if (s.find(n)) |b| {
                    b.times += 1;
                    b.ready = @min(b.ready, ready);
                    if (ss.start < b.at) {
                        b.at = ss.start;
                        b.stmt_end = ss.end;
                        b.name_start = ns.start;
                        b.name_end = ns.end;
                        b.node = stmt;
                    }
                    return;
                }
                try s.names.append(l.a, .{
                    .name = n,
                    .kind = kind,
                    .at = ss.start,
                    .stmt_end = ss.end,
                    .name_start = ns.start,
                    .name_end = ns.end,
                    .ready = ready,
                    .node = stmt,
                });
            }

            /// The names a pattern binds.
            fn bindPattern(l: *Linter, p: *const Pattern, s: *Scope, depth: u32) Error!void {
                if (depth > max_walk) return;
                switch (p.*) {
                    .bind => |n| try l.add(s, n, .pattern, null, n),
                    .ok, .err => |inner| try l.bindPattern(inner, s, depth + 1),
                    .list => |lp| {
                        for (lp.items) |*item| try l.bindPattern(item, s, depth + 1);
                        if (lp.rest) |r| try l.add(s, r, .pattern, null, r);
                    },
                    .record => |fps| for (fps) |*fp| {
                        if (fp.pat) |*sub| try l.bindPattern(sub, s, depth + 1) else try l.add(s, fp.key, .pattern, null, fp.key);
                    },
                    .wild, .lit => {},
                }
            }

            /// The names bound in a scope: what a `let`, `def`, `for` or
            /// pattern anywhere in it binds, since a block under `if`,
            /// `for`, `while`, `try` or an arm binds in the enclosing
            /// frame. A function's body is its own scope and is skipped.
            fn collect(l: *Linter, n: *const Node, s: *Scope, depth: u32) Error!void {
                if (depth > max_walk) return;
                switch (n.*) {
                    .let => |x| {
                        try l.add(s, x.name, .let, n, x.name);
                        try l.collect(x.expr, s, depth + 1);
                    },
                    .def => |x| try l.add(s, x.name, .def, n, x.name),
                    .fn_ => {},
                    .for_ => |x| {
                        try l.add(s, x.name, .for_, n, x.name);
                        try l.collect(x.iter, s, depth + 1);
                        try l.collect(x.body, s, depth + 1);
                    },
                    .match_ => |m| {
                        try l.collect(m.subject, s, depth + 1);
                        for (m.arms) |*arm| {
                            try l.bindPattern(&arm.pat, s, 0);
                            if (arm.guard) |g| try l.collect(g, s, depth + 1);
                            try l.collect(arm.body, s, depth + 1);
                        }
                    },
                    else => try eachKid(n, CollectV{ .l = l, .s = s, .depth = depth }),
                }
            }

            const CollectV = struct {
                l: *Linter,
                s: *Scope,
                depth: u32,
                fn visit(v: CollectV, n: *const Node) Error!void {
                    return v.l.collect(n, v.s, v.depth + 1);
                }
            };

            /// A function's scope: its parameters and implicit names, then
            /// its body's bindings, then the checks over the body.
            fn functionScope(l: *Linter, owner: *const Node, params: []const []const u8, shapes: []const ?Shape, body: *const Node, implicit: []const []const u8, parent: *Scope, depth: u32) Error!void {
                const s = try l.newScope(parent, false, l.spanOf(owner));
                for (implicit) |n| try l.add(s, n, .implicit, null, null);
                for (params) |p| try l.add(s, p, .param, owner, p);
                try l.collect(body, s, depth + 1);
                for (shapes) |sh| if (sh) |x| try l.shapeUses(x, s, 0);
                try l.check(body, s, depth + 1, false);
                try l.unused(s);
            }

            fn use(l: *Linter, sp: Span, n: []const u8, s: *Scope) Error!void {
                var cur: ?*Scope = s;
                while (cur) |sc| : (cur = sc.parent) {
                    if (sc.find(n)) |b| {
                        b.uses += 1;
                        try l.refs.append(l.a, .{ .start = sp.start, .end = sp.end, .binding = b });
                        if (sc == s and b.kind == .let and sp.start < b.ready) {
                            if (s.parent != null and s.parent.?.resolve(n) != null) return; // the outer one, until then
                            try l.report(sp, .err, .@"used-before-let", "${s} is used before `let {s}`", .{ n, n });
                        }
                        return;
                    }
                }
                try l.report(sp, .err, .unbound, "${s} is not bound anywhere in scope", .{n});
            }

            fn unused(l: *Linter, s: *Scope) Error!void {
                if (s.file_level) return;
                for (s.names.items) |b| {
                    if (b.uses > 0 or b.name.len == 0 or b.name[0] == '_') continue;
                    const sp: Span = .{ .start = b.name_start, .end = b.name_end };
                    switch (b.kind) {
                        .let => try l.report(sp, .warn, .unused, "let {s} is never used", .{b.name}),
                        .param => try l.report(sp, .warn, .unused, "parameter {s} is never used (a name that starts with `_` is meant unused)", .{b.name}),
                        else => {},
                    }
                }
            }

            // ------------------------------------------------- checks

            /// The walk: the rules about a node (`checkHere`, a frame of
            /// its own so that the recursion's frames stay small: a level
            /// of the walk is a frame of this and one of `eachKid`), then
            /// what is below it.
            fn check(l: *Linter, n: *const Node, s: *Scope, depth: u32, piped: bool) Error!void {
                if (@import("builtin").is_test) low_frame = @min(low_frame, @frameAddress());
                if (depth > max_walk) return l.tooDeep(n);
                try l.path.append(l.a, n);
                defer _ = l.path.pop();
                try l.checkHere(n, s, piped);
                switch (n.*) {
                    .def => |*x| try l.functionScope(n, x.params, x.param_shapes, x.body, &.{"in"}, s, depth),
                    .fn_ => |*x| if (x.implicit)
                        try l.functionScope(n, &.{}, &.{}, x.body, &implicit_names, s, depth)
                    else
                        try l.functionScope(n, x.params, x.param_shapes, x.body, &.{"in"}, s, depth),
                    .pipeline => |*p| for (p.stages, 0..) |stage, i| try l.check(stage, s, depth + 1, i > 0),
                    // A trailing `?` keeps what it unwraps where it was.
                    .unwrap => |inner| try l.check(inner, s, depth + 1, piped),
                    else => try eachKid(n, CheckV{ .l = l, .s = s, .depth = depth }),
                }
            }

            /// The rules about one node, not what is below it.
            noinline fn checkHere(l: *Linter, n: *const Node, s: *Scope, piped: bool) Error!void {
                switch (n.*) {
                    .let => |*x| {
                        try l.letShape(x.shape, x.expr);
                        if (x.shape) |sh| {
                            try l.shapeUses(sh, s, 0);
                            try l.shapeKeys(sh, 0);
                        }
                    },
                    .def => |*x| {
                        for (mshl.builtin_names) |b| if (std.mem.eql(u8, b, x.name)) {
                            try l.report(l.nameSpan(x.name), .warn, .@"shadows-builtin", "def {s} shadows the builtin `{s}`", .{ x.name, x.name });
                            break;
                        };
                        for (x.param_shapes) |sh| if (sh) |y| try l.shapeKeys(y, 0);
                        if (x.ret) |r| try l.shapeKeys(r, 0);
                    },
                    .fn_ => |*x| for (x.param_shapes) |sh| if (sh) |y| try l.shapeKeys(y, 0),
                    .var_ => |name| try l.use(l.varSpan(name), name, s),
                    // `${name.field}` uses `name`; what follows the dot is the value's.
                    .interp => |parts| for (parts) |part| switch (part) {
                        .var_ => |path| {
                            const head = std.mem.sliceTo(path, '.');
                            const o = l.off(path);
                            const sp: Span = if (o) |x| .{ .start = x -| 2, .end = x + @as(u32, @intCast(path.len)) + 1 } else l.spanOf(n);
                            try l.use(sp, head, s);
                        },
                        .text => {},
                    },
                    .call => |*c| {
                        // A command naming a binding in scope may call it
                        // (a name bound to a function is called first):
                        // that reads it. A `def` is referred to by it.
                        if (s.resolve(c.name)) |b| {
                            b.uses += 1;
                            if (b.kind == .def) {
                                const sp = l.nameSpan(c.name);
                                try l.refs.append(l.a, .{ .start = sp.start, .end = sp.end, .binding = b });
                            }
                        }
                        try l.callShape(c.name, c.args, s, piped);
                    },
                    .pipeline => |*p| {
                        try l.lazyEffects(p.stages, s);
                        try l.endless(p.stages);
                    },
                    .match_ => |*m| {
                        try l.matchArms(n, m.arms);
                        if (m.shape) |sh| {
                            try l.shapeUses(sh, s, 0);
                            try l.shapeKeys(sh, 0);
                        }
                        for (m.arms) |*arm| try l.patternKeys(&arm.pat, 0);
                    },
                    .shape_lit => |*sh| {
                        try l.shapeUses(sh.*, s, 0);
                        try l.shapeKeys(sh.*, 0);
                    },
                    else => {},
                }
            }

            const CheckV = struct {
                l: *Linter,
                s: *Scope,
                depth: u32,
                fn visit(v: CheckV, n: *const Node) Error!void {
                    return v.l.check(n, v.s, v.depth + 1, false);
                }
            };

            /// A `$shape` named in a shape reads it.
            fn shapeUses(l: *Linter, sh: Shape, s: *Scope, depth: u32) Error!void {
                if (depth > max_walk) return;
                switch (sh) {
                    .ref => |n| try l.use(l.varSpan(n), n, s),
                    .list_of, .ok, .err => |inner| try l.shapeUses(inner.*, s, depth + 1),
                    .one_of => |alts| for (alts) |alt| try l.shapeUses(alt, s, depth + 1),
                    .record_of => |fields| for (fields) |f| try l.shapeUses(f.shape, s, depth + 1),
                    else => {},
                }
            }

            /// A record shape that names a key twice.
            fn shapeKeys(l: *Linter, sh: Shape, depth: u32) Error!void {
                if (depth > max_walk) return;
                switch (sh) {
                    .list_of, .ok, .err => |inner| try l.shapeKeys(inner.*, depth + 1),
                    .one_of => |alts| for (alts) |alt| try l.shapeKeys(alt, depth + 1),
                    .record_of => |fields| for (fields, 0..) |f, i| {
                        for (fields[0..i]) |e| if (std.mem.eql(u8, e.key, f.key)) {
                            try l.report(l.nameSpan(f.key), .warn, .@"duplicate-key", "shape: `{s}:` given twice", .{f.key});
                            break;
                        };
                        try l.shapeKeys(f.shape, depth + 1);
                    },
                    else => {},
                }
            }

            /// A record pattern that names a key twice.
            fn patternKeys(l: *Linter, p: *const Pattern, depth: u32) Error!void {
                if (depth > max_walk) return;
                switch (p.*) {
                    .ok, .err => |inner| try l.patternKeys(inner, depth + 1),
                    .list => |lp| for (lp.items) |*item| try l.patternKeys(item, depth + 1),
                    .record => |fps| for (fps, 0..) |*fp, i| {
                        for (fps[0..i]) |e| if (std.mem.eql(u8, e.key, fp.key)) {
                            try l.report(l.nameSpan(fp.key), .warn, .@"duplicate-key", "pattern: `{s}` given twice", .{fp.key});
                            break;
                        };
                        if (fp.pat) |*sub| try l.patternKeys(sub, depth + 1);
                    },
                    .wild, .bind, .lit => {},
                }
            }

            /// A command's arguments against what is known of it before it
            /// runs: a function of this file's takes as many as it has
            /// parameters, and a verb of the language what its signature
            /// says. Both are errors where they run. A name the file binds
            /// some other way (or twice), and a host's command, are not
            /// judged: the lint cannot know a host's commands.
            fn callShape(l: *Linter, name: []const u8, args: []const *Node, s: *Scope, piped: bool) Error!void {
                const at = l.nameSpan(name);
                const n = args.len;
                if (s.resolve(name)) |b| {
                    if (b.kind != .def or b.times != 1) return;
                    const def = b.node orelse return;
                    if (def.* != .def) return;
                    const want = def.def.params.len;
                    if (n != want) try l.report(at, .err, .arity, "{s}: {d} argument(s) expected, got {d}", .{ name, want, n });
                    return;
                }
                if (inList(&no_such, name)) {
                    return l.report(at, .err, .@"no-such-word", "msh has no `{s}`: {s}", .{ name, if (std.mem.eql(u8, name, "return")) "a function answers its last value, and `?` leaves early with an err" else "a loop runs to its end; `take-while`, `find` and `first` stop a pipeline early" });
                }
                const sig = mshl.builtinSignature(name) orelse return;
                var required: usize = 0;
                for (sig.params) |p| {
                    if (!p.optional) required += 1;
                }
                if (n < required) {
                    var need: std.ArrayList(u8) = .empty;
                    for (sig.params[n..]) |p| {
                        if (p.optional) continue;
                        if (need.items.len > 0) try need.append(l.a, ' ');
                        try need.appendSlice(l.a, p.name);
                    }
                    return l.report(at, .err, .arity, "{s}: {s} expected", .{ name, need.items });
                }
                if (n > sig.params.len and sig.rest == null) return l.report(at, .err, .arity, "{s}: {d} argument(s) at most, got {d}", .{ name, sig.params.len, n });
                // A verb that takes its one value from the pipe or as an
                // argument, given both.
                if (n > 0 and sig.params.len == 1 and sig.params[0].optional and
                    (std.mem.eql(u8, sig.params[0].name, "value") or std.mem.eql(u8, sig.params[0].name, "text")) and piped)
                {
                    return l.report(at, .err, .@"input-twice", "{s}: its value comes down the pipe or as an argument, not both", .{name});
                }
                // A literal that cannot be what the parameter is: quoted
                // text where a count goes, any value where a function goes.
                const k = @min(n, sig.params.len);
                for (args[0..k], sig.params[0..k]) |arg, param| {
                    const lit = literalKind(arg) orelse continue;
                    const sp = l.spanOf(arg);
                    const quoted = sp.end > sp.start and l.src[sp.start] == '"';
                    const wrong = switch (param.shape) {
                        .int => lit == .string and quoted,
                        .function => true,
                        else => false,
                    };
                    if (wrong) try l.report(sp, .err, .@"argument-kind", "{s}: {s} is {s}, not {s}", .{ name, param.name, std.mem.trim(u8, l.text(sp), "\""), if (param.shape == .int) "int" else "function" });
                }
            }

            /// A typed `let name: SHAPE = LITERAL` whose shape is one
            /// primitive type and whose value a plain literal: the
            /// interpreter matches by exact kind, so a mismatch is certain.
            /// Anything less certain (a union, a list shape, a word, a
            /// `$shape`; a value that is not a literal) is left to it.
            fn letShape(l: *Linter, shape: ?Shape, value: *const Node) Error!void {
                const sh = shape orelse return;
                const want: []const u8 = switch (sh) {
                    .any, .nothing, .bool, .int, .float, .string, .bytes, .list, .record, .table, .function, .result, .shape => @tagName(sh),
                    else => return,
                };
                const lit = literalKind(value) orelse return;
                if (satisfiesShape(lit, sh)) return;
                try l.report(l.spanOf(value), .err, .@"let-shape", "a {s} value cannot be a {s}", .{ @tagName(lit), want });
            }

            // ------------------------------------------------- match

            fn matchArms(l: *Linter, n: *const Node, arms: []const mshl.Arm) Error!void {
                var catch_all = false;
                for (arms, 0..) |*arm, i| {
                    const sp = l.spanOf(arm);
                    if (catch_all) {
                        try l.report(sp, .err, .@"unreachable-arm", "unreachable arm: a catch-all arm comes before it", .{});
                        continue;
                    }
                    for (arms[0..i]) |*e| if (e.guard == null and covers(&e.pat, &arm.pat)) {
                        try l.report(sp, .err, .@"unreachable-arm", "unreachable arm: an arm before it matches everything this one does", .{});
                        break;
                    };
                    if (arm.guard == null and irrefutable(&arm.pat)) catch_all = true;
                }
                const missing = mshl.matchUncovered(l.a, n) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                if (missing) |m| try l.report(l.spanOf(n), .err, .@"match-uncovered", "match: the arms do not cover {s}", .{m});
            }

            // ------------------------------------------------- pipelines

            /// A pipeline is pulled from its end, so `map` runs its block
            /// only for the items that are asked for. When the block does
            /// something (removes a file, sends a message) and a later
            /// stage stops early (`first`, `find` ...), it happens for some
            /// items and not the rest: almost never what was meant.
            fn lazyEffects(l: *Linter, stages: []const *Node, s: *Scope) Error!void {
                for (stages, 0..) |stage, i| {
                    const verb = stageName(stage);
                    if (!inList(&block_stages, verb)) continue;
                    const what = try l.effectIn(stage, s, 0, 0) orelse continue;
                    for (stages[i + 1 ..]) |later| {
                        const name = stageName(later);
                        if (inList(&stoppers, name)) {
                            try l.report(l.nameSpan(verb), .warn, .@"lazy-effect", "`{s}` runs its block only for the items `{s}` asks for, and this block does something (`{s}`): use `each` to do it for every item, or put `eager` before `{s}`", .{ verb, name, what, name });
                            break;
                        }
                        if (!inList(&passers, name)) break;
                    }
                }
            }

            /// The name of what in the subtree does something, if any.
            fn effectIn(l: *Linter, n: *const Node, s: *Scope, depth: u32, walk: u32) Error!?[]const u8 {
                if (walk > max_walk) return null;
                switch (n.*) {
                    .pipeline => |p| if (p.redirect != null) return ">",
                    // `$m.tidy ...` where `m` is a module: what the module's
                    // function does; `$f ...` where `let f` is a function.
                    .callv => |c| {
                        if (try l.moduleEffect(c.callee, s)) return l.text(l.spanOf(c.callee));
                        if (c.callee.* == .var_) if (try l.letEffect(c.callee.var_, s, depth)) return l.text(l.spanOf(c.callee));
                    },
                    .call => |c| {
                        if (inList(&effect_names, c.name)) return c.name;
                        // A function of this file's: what its body does, it does.
                        if (depth < 4) if (s.resolve(c.name)) |b| if (b.kind == .def) if (b.node) |d| if (d.* == .def) {
                            if (try l.effectIn(d.def.body, s, depth + 1, walk + 1) != null) return c.name;
                        };
                        // A name bound with `let` to a function is called by it.
                        if (try l.letEffect(c.name, s, depth)) return c.name;
                    },
                    else => {},
                }
                var v: EffectV = .{ .l = l, .s = s, .depth = depth, .walk = walk };
                try eachKid(n, &v);
                return v.found;
            }

            const EffectV = struct {
                l: *Linter,
                s: *Scope,
                depth: u32,
                walk: u32,
                found: ?[]const u8 = null,
                fn visit(v: *EffectV, n: *const Node) Error!void {
                    if (v.found != null) return;
                    v.found = try v.l.effectIn(n, v.s, v.depth, v.walk + 1);
                }
            };

            /// Does calling `name` do something, when `name` is bound with
            /// `let` to a function: a module's (`let f = $m.tidy`), or one
            /// written there (`let f = fn [x] { rm $x }`)?
            fn letEffect(l: *Linter, name: []const u8, s: *Scope, depth: u32) Error!bool {
                if (depth >= 4) return false;
                const b = s.resolve(name) orelse return false;
                if (b.kind != .let) return false;
                const stmt = b.node orelse return false;
                if (stmt.* != .let) return false;
                const value = stmt.let.expr;
                if (value.* == .field) return l.moduleEffect(value, s);
                if (value.* == .fn_ and !value.fn_.implicit) return (try l.effectIn(value, s, depth + 1, 0)) != null;
                return false;
            }

            /// Is `callee` a function of a module (`$m.name`, with `let m =
            /// (use ...)` in scope) that does something? The module is read
            /// through `Options.modules`; one that cannot be found says
            /// nothing.
            fn moduleEffect(l: *Linter, callee: *const Node, s: *Scope) Error!bool {
                if (callee.* != .field) return false;
                const base = callee.field.base;
                if (base.* != .var_) return false;
                const b = s.resolve(base.var_) orelse return false;
                if (b.kind != .let) return false;
                const stmt = b.node orelse return false;
                const module = useOf(stmt, 0) orelse return false;
                const loader = l.opts.modules orelse return false;
                const text_ = loader.load(loader.ctx, l.a, l.opts.path, module) orelse return false;
                const parsed = (mshl.parseSpans(l.a, text_) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return false,
                }) orelse return false;
                return defDoes(parsed.stmts, callee.field.name, 0);
            }

            /// `range N` has no end. Bound to a name, shown, sorted or
            /// counted it is asked for whole, which never finishes. Nothing
            /// is said when a later stage takes only some, when the
            /// pipeline is what a function answers (whoever called it may
            /// stop it), when it is what a `for` walks, or when a later
            /// stage is one the lint does not know.
            fn endless(l: *Linter, stages: []const *Node) Error!void {
                if (stages.len == 0) return;
                const head = stages[0];
                if (head.* != .call or !std.mem.eql(u8, head.call.name, "range") or head.call.args.len != 1) return;
                const at = l.nameSpan(head.call.name);
                for (stages[1..]) |stage| {
                    const name = stageName(stage);
                    if (name.len == 0) return; // not a command: not known here
                    if (inList(&stoppers, name)) return;
                    if (inList(&passers, name)) continue;
                    // What a host's command or a function of the program's
                    // does with it is not known here. Any other verb of the
                    // language wants every item (`sort`, `len`, `last`).
                    if (mshl.builtinSignature(name) == null) return;
                    return l.report(at, .warn, .@"endless-range", "`range` with no end is asked for whole here, by `{s}`, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find` before `{s}`", .{ name, name });
                }
                if (l.handedOn()) return;
                try l.report(at, .warn, .@"endless-range", "`range` with no end is asked for whole here, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find`", .{});
            }

            /// Is the pipeline being checked (the last of `path`) handed on
            /// unmade: the last statement of a function (through any `if`,
            /// `match` or block it ends in), or what a `for` walks?
            fn handedOn(l: *const Linter) bool {
                const path = l.path.items;
                if (path.len < 2) return false;
                var cur = path[path.len - 1];
                var i = path.len - 1;
                while (i > 0) {
                    i -= 1;
                    const parent = path[i];
                    switch (parent.*) {
                        .for_ => |f| return f.iter == cur,
                        .block => |stmts| {
                            if (stmts.len == 0 or stmts[stmts.len - 1] != cur) return false;
                            if (i == 0) return false;
                            switch (path[i - 1].*) {
                                .def, .fn_ => return true,
                                else => {},
                            }
                        },
                        .if_, .match_ => {},
                        // A statement that is one expression (a `match`,
                        // an `if` as a value) is a pipeline of that stage.
                        // A pipeline in brackets is a value, made whole.
                        .pipeline => |p| if (p.stages.len != 1 or p.redirect != null or cur.* == .pipeline) return false,
                        else => return false,
                    }
                    cur = parent;
                }
                return false;
            }
        };

        // ------------------------------------------------- tree helpers

        /// Each node directly below `n`, to `v.visit`.
        fn eachKid(n: *const Node, v: anytype) Error!void {
            switch (n.*) {
                .let => |*x| try v.visit(x.expr),
                .def => |*x| try v.visit(x.body),
                .if_ => |*x| {
                    try v.visit(x.cond);
                    try v.visit(x.then);
                    if (x.else_) |e| try v.visit(e);
                },
                .for_ => |*x| {
                    try v.visit(x.iter);
                    try v.visit(x.body);
                },
                .while_ => |*x| {
                    try v.visit(x.cond);
                    try v.visit(x.body);
                },
                .block => |stmts| for (stmts) |st| try v.visit(st),
                .pipeline => |*p| for (p.stages) |st| try v.visit(st),
                .call => |*c| for (c.args) |arg| try v.visit(arg),
                .callv => |*c| {
                    try v.visit(c.callee);
                    for (c.args) |arg| try v.visit(arg);
                },
                .field => |*f| try v.visit(f.base),
                .list => |items| for (items) |it| try v.visit(it),
                .record => |fields| for (fields) |*f| try v.visit(f.value),
                .binop => |*b| {
                    try v.visit(b.lhs);
                    try v.visit(b.rhs);
                },
                .unop => |*u| try v.visit(u.operand),
                .fn_ => |*f| try v.visit(f.body),
                .match_ => |*m| {
                    try v.visit(m.subject);
                    for (m.arms) |*arm| {
                        if (arm.guard) |g| try v.visit(g);
                        try v.visit(arm.body);
                    }
                },
                .try_, .unwrap => |inner| try v.visit(inner),
                .lit, .word, .var_, .interp, .shape_lit => {},
            }
        }

        /// A pipeline stage's command name; empty for anything else.
        fn stageName(stage: *const Node) []const u8 {
            return switch (stage.*) {
                .call => |c| c.name,
                .unwrap => |inner| stageName(inner),
                else => "",
            };
        }

        fn irrefutable(p: *const Pattern) bool {
            return p.* == .wild or p.* == .bind;
        }

        /// Does an arm with pattern `e` (no guard) take every value an arm
        /// with pattern `q` could?
        fn covers(e: *const Pattern, q: *const Pattern) bool {
            if (irrefutable(e)) return true;
            return switch (e.*) {
                .lit => |a| q.* == .lit and mshl.sameLiteral(a, q.lit),
                .ok => |inner| q.* == .ok and irrefutable(inner),
                .err => |inner| q.* == .err and irrefutable(inner),
                else => false,
            };
        }

        const Lit = enum { int, float, string, bool, nothing, list, record };

        /// The kind of a plain literal, or null for anything the lint
        /// cannot pin down without running (a command, a variable, an
        /// expression, a string with `${...}` in it).
        fn literalKind(n: *const Node) ?Lit {
            return switch (n.*) {
                .lit => |v| switch (v) {
                    .int => .int,
                    .float => .float,
                    .str => .string,
                    .bool => .bool,
                    .nothing => .nothing,
                    else => null,
                },
                // A bare word in an expression is its text (under
                // `where` it may be a row's field, and no `let` is there).
                .word => .string,
                .list => .list,
                .record => .record,
                else => null,
            };
        }

        /// Whether a literal of kind `lit` could have the primitive shape
        /// `want`; the interpreter matches by exact kind. A list literal is
        /// allowed for `table` (it may be a list of records); `bytes`,
        /// `function`, `result` and `shape` have no literal.
        fn satisfiesShape(lit: Lit, want: Shape) bool {
            return switch (want) {
                .any => true,
                .int => lit == .int,
                .float => lit == .float,
                .string => lit == .string,
                .bool => lit == .bool,
                .nothing => lit == .nothing,
                .list => lit == .list,
                .record => lit == .record,
                .table => lit == .list,
                .bytes, .function, .result, .shape => false,
                else => true,
            };
        }

        /// What a statement `use`s, if it does: `let m = (use lib/x.msh)`.
        fn useOf(n: *const Node, depth: u32) ?[]const u8 {
            if (depth > max_walk) return null;
            if (n.* == .call and std.mem.eql(u8, n.call.name, "use")) {
                if (n.call.args.len == 0) return null;
                const arg = n.call.args[0];
                return if (arg.* == .lit and arg.lit == .str) arg.lit.str else null;
            }
            var v: UseV = .{ .depth = depth };
            eachKid(n, &v) catch {};
            return v.found;
        }

        const UseV = struct {
            depth: u32,
            found: ?[]const u8 = null,
            fn visit(v: *UseV, n: *const Node) Error!void {
                if (v.found == null) v.found = useOf(n, v.depth + 1);
            }
        };

        /// Does the module's top-level `def name` do something: call one
        /// of `effect_names`, redirect, or call another of the module's
        /// own functions that does?
        fn defDoes(stmts: []const *Node, name: []const u8, depth: u32) bool {
            for (stmts) |st| {
                if (st.* != .def or !std.mem.eql(u8, st.def.name, name)) continue;
                return doesIn(stmts, st.def.body, depth, 0);
            }
            return false;
        }

        fn doesIn(stmts: []const *Node, n: *const Node, depth: u32, walk: u32) bool {
            if (walk > max_walk) return false;
            switch (n.*) {
                .pipeline => |p| if (p.redirect != null) return true,
                .call => |c| {
                    if (inList(&effect_names, c.name)) return true;
                    if (depth < 4 and defDoes(stmts, c.name, depth + 1)) return true;
                },
                else => {},
            }
            var v: DoesV = .{ .stmts = stmts, .depth = depth, .walk = walk };
            eachKid(n, &v) catch {};
            return v.found;
        }

        const DoesV = struct {
            stmts: []const *Node,
            depth: u32,
            walk: u32,
            found: bool = false,
            fn visit(v: *DoesV, n: *const Node) Error!void {
                if (!v.found) v.found = doesIn(v.stmts, n, v.depth, v.walk + 1);
            }
        };

        fn byStart(_: void, x: Problem, y: Problem) bool {
            return x.start < y.start;
        }

        /// Read `src` (from `opts.path`): the parser's refusals when it
        /// does not parse, else the rules' problems, in source order, with
        /// the scopes and references a language server answers from.
        pub fn analyze(a: std.mem.Allocator, src: []const u8, opts: Options) Error!Analysis {
            var top_scopes: std.ArrayList(*Scope) = .empty;
            // One parse when the text is sound (the usual case, and the
            // only one the checker calls this for): the parser reads it
            // whole, and only the lexer's own refusals are looked for
            // besides, as `check` would. When it is not, `check` says why.
            const maybe = mshl.parseSpans(a, src) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            var lexed: std.ArrayList(mshl.Problem) = .empty;
            if (maybe != null) mshl.lexRefusals(a, src, &lexed) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
            const refused: []const mshl.Problem = if (maybe == null) mshl.check(a, src) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => &[_]mshl.Problem{},
            } else lexed.items;
            if (refused.len > 0) {
                const out = try a.alloc(Problem, @min(refused.len, opts.max));
                for (out, refused[0..out.len]) |*o, p| o.* = .{
                    .start = p.start,
                    .end = p.end,
                    .severity = if (p.severity == .err) .err else .warn,
                    .rule = .syntax,
                    .msg = p.msg,
                };
                const top = try a.create(Scope);
                top.* = .{ .parent = null, .file_level = true, .start = 0, .end = @intCast(src.len) };
                try top_scopes.append(a, top);
                return .{ .src = src, .problems = out, .scopes = top_scopes.items, .refs = &.{}, .parsed = false };
            }
            const parsed = maybe orelse {
                const top = try a.create(Scope);
                top.* = .{ .parent = null, .file_level = true, .start = 0, .end = @intCast(src.len) };
                try top_scopes.append(a, top);
                return .{ .src = src, .problems = &.{}, .scopes = top_scopes.items, .refs = &.{}, .parsed = false };
            };
            var l: Linter = .{ .a = a, .src = src, .opts = opts, .spans = &parsed.spans };
            const top = try l.newScope(null, true, .{ .start = 0, .end = @intCast(src.len) });
            for (implicit_names) |n| try l.add(top, n, .implicit, null, null);
            for (script_names) |n| try l.add(top, n, .implicit, null, null);
            for (parsed.stmts) |st| try l.collect(st, top, 0);
            for (parsed.stmts) |st| try l.check(st, top, 0, false);
            std.mem.sort(Problem, l.problems.items, {}, byStart);
            return .{ .src = src, .problems = l.problems.items, .scopes = l.scopes.items, .refs = l.refs.items, .parsed = true };
        }

        /// The problems of `src`, in source order.
        pub fn lint(a: std.mem.Allocator, src: []const u8, opts: Options) Error![]Problem {
            return (try analyze(a, src, opts)).problems;
        }
    };
}
