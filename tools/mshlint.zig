//! mshlint — what the interpreter would only tell you when the line
//! runs, told before: built on the tree-sitter grammar (tools/mshtree.zig)
//! like mshfmt. The checks:
//!
//!   syntax     a file that does not parse, with where
//!   unbound    `$x` with no `let x`, parameter, `for x`, pattern or
//!              implicit name (`$it`, `$in`, `$acc`, `$req`) in any
//!              enclosing scope; `$x` used before its `let` in the
//!              same scope
//!   unused     a `let` inside a function that nothing reads (the file's
//!              own top level is a module's exports, so not there)
//!   match      not exhaustive (the interpreter's rule: a catch-all, or
//!              `ok _` and `err _`, or `true` and `false`) — unless the
//!              subject carries a shape, which the interpreter checks
//!              the arms against where the match runs — and an arm
//!              after a catch-all that can never match
//!   record     the same key twice in one literal
//!   def        a `def` that shadows a builtin command
//!   unit       under conf/units/, conf/session/ and conf/sessiongui/, the
//!              unit table's checks (shared/units.zig, which init reads
//!              its keys through): a key init does not read (it ignores
//!              it silently), a value of the wrong kind or outside its
//!              set, and what init refuses or leaves out; and a session
//!              shell without the system store
//!
//! Usage: mshlint FILE...  |  mshlint --stdin [NAME]. Diagnostics are
//! `path:line:col: message`; the exit code is 1 if there were any.
//!
//! The analysis behind the checks — scopes, bindings and every
//! reference resolved to its binding — is `analyze`, which the language
//! server (tools/mshls.zig) uses for hover, definition and completion.

const std = @import("std");
const ts = @import("mshtree");
const mshl = @import("mshl");
const mshcomplete = @import("mshcomplete");
const shared = @import("shared");
const c = ts.c;

pub const Error = ts.Error;

pub const Diag = struct {
    line: u32,
    col: u32,
    /// The byte range the diagnostic covers.
    start: u32,
    end: u32,
    /// An error is what would fail when the line runs; a warning is
    /// what runs but probably not as meant.
    severity: enum { err, warn },
    msg: []const u8,
};

/// Names a block argument or a function gets without declaring them, and
/// those bound for a whole script by whatever runs it (`$args`): the one
/// list completion has (lib/complete.zig), names only.
const implicit_names = namesOf(&mshcomplete.implicit_names);
const script_names = namesOf(&mshcomplete.script_names);
fn namesOf(comptime list: []const mshcomplete.Implicit) [list.len][]const u8 {
    var out: [list.len][]const u8 = undefined;
    for (list, 0..) |i, k| out[k] = i.name;
    return out;
}

/// A unit file is read as init reads it, by the unit table
/// (shared/units.zig) the Editor's checker uses too.
const Units = shared.units.Reader(mshl);

pub const Binding = struct {
    name: []const u8,
    kind: enum { let, def, param, for_, pattern, implicit },
    /// Where the statement that first binds the name starts and ends
    /// (for `used before`, and for hover's text).
    at: u32,
    stmt_end: u32 = 0,
    /// The name itself, at the first binding (go-to-definition lands
    /// here; nothing, for an implicit name).
    name_start: u32 = 0,
    name_end: u32 = 0,
    uses: u32 = 0,
};

pub const Scope = struct {
    parent: ?*Scope,
    /// The file's top level: a module's exports, never "unused".
    file_level: bool,
    /// The bytes the scope covers (a function's body; the whole file).
    start: u32 = 0,
    end: u32 = 0,
    names: std.ArrayList(Binding) = .empty,

    pub fn find(s: *Scope, name: []const u8) ?*Binding {
        for (s.names.items) |*b| if (std.mem.eql(u8, b.name, name)) return b;
        return null;
    }

    /// The binding a name resolves to from this scope.
    pub fn resolve(s: *Scope, name: []const u8) ?*Binding {
        var cur: ?*Scope = s;
        while (cur) |sc| : (cur = sc.parent) if (sc.find(name)) |b| return b;
        return null;
    }

    fn add(s: *Scope, a: std.mem.Allocator, name: []const u8, k: @FieldType(Binding, "kind"), stmt: ?c.TSNode, name_node: ?c.TSNode) Error!void {
        const at: u32 = if (stmt) |n| ts.startByte(n) else 0;
        // The name's span is the name itself (an annotated name's token
        // carries its colon; that is not part of the name).
        const name_start: u32 = if (name_node) |n| ts.startByte(n) else 0;
        const name_end: u32 = if (name_node != null) name_start + @as(u32, @intCast(name.len)) else 0;
        if (s.find(name)) |b| {
            if (at < b.at) {
                b.at = at;
                b.stmt_end = if (stmt) |n| ts.endByte(n) else 0;
                b.name_start = name_start;
                b.name_end = name_end;
            }
            return;
        }
        try s.names.append(a, .{
            .name = name,
            .kind = k,
            .at = at,
            .stmt_end = if (stmt) |n| ts.endByte(n) else 0,
            .name_start = name_start,
            .name_end = name_end,
        });
    }
};

/// A reference resolved to its binding.
pub const Ref = struct { start: u32, end: u32, binding: *Binding };

const Linter = struct {
    a: std.mem.Allocator,
    src: []const u8,
    /// The file's own path: where a module it uses is looked for from.
    path: []const u8 = "",
    root: c.TSNode,
    diags: std.ArrayList(Diag) = .empty,
    scopes: std.ArrayList(*Scope) = .empty,
    refs: std.ArrayList(Ref) = .empty,

    fn report(l: *Linter, node: c.TSNode, comptime fmt: []const u8, args: anytype) Error!void {
        return l.reportAt(node, .err, fmt, args);
    }

    fn warn(l: *Linter, node: c.TSNode, comptime fmt: []const u8, args: anytype) Error!void {
        return l.reportAt(node, .warn, fmt, args);
    }

    fn reportAt(l: *Linter, node: c.TSNode, severity: @FieldType(Diag, "severity"), comptime fmt: []const u8, args: anytype) Error!void {
        const lc = ts.lineCol(node);
        try l.diags.append(l.a, .{
            .line = lc.line,
            .col = lc.col,
            .start = ts.startByte(node),
            .end = ts.endByte(node),
            .severity = severity,
            .msg = try std.fmt.allocPrint(l.a, fmt, args),
        });
    }

    fn newScope(l: *Linter, parent: ?*Scope, file_level: bool, start: u32, end: u32) Error!*Scope {
        const s = try l.a.create(Scope);
        s.* = .{ .parent = parent, .file_level = file_level, .start = start, .end = end };
        try l.scopes.append(l.a, s);
        return s;
    }

    // ------------------------------------------------------------ syntax

    fn syntax(l: *Linter, node: c.TSNode) Error!void {
        if (c.ts_node_is_missing(node)) return l.report(node, "syntax error: missing `{s}`", .{ts.kind(node)});
        if (ts.is(node, "ERROR")) {
            const t = ts.text(l.src, node);
            const shown = if (std.mem.indexOfScalar(u8, t, '\n')) |nl| t[0..nl] else t;
            return l.report(node, "syntax error at `{s}`", .{shown});
        }
        var i: u32 = 0;
        while (i < ts.childCount(node)) : (i += 1) try l.syntax(ts.child(node, i));
    }

    // ------------------------------------------------------------ scopes

    /// The names bound in `node`'s scope: what a `let`, `def`, `for`
    /// or pattern anywhere in it binds — anywhere, because a block
    /// under `if`/`for`/`while`/`try`/an arm binds in the enclosing
    /// frame. Function bodies are their own scopes and are skipped.
    fn collect(l: *Linter, node: c.TSNode, s: *Scope) Error!void {
        const k = ts.kind(node);
        if (std.mem.eql(u8, k, "let_statement")) {
            const name = boundName(node).?;
            try s.add(l.a, bareName(ts.text(l.src, name)), .let, node, name);
        } else if (std.mem.eql(u8, k, "def_statement")) {
            const name = ts.field(node, "name").?;
            try s.add(l.a, ts.text(l.src, name), .def, node, name);
            return; // the body is its own scope
        } else if (std.mem.eql(u8, k, "fn_expression") or std.mem.eql(u8, k, "lambda_block")) {
            return;
        } else if (std.mem.eql(u8, k, "for_statement")) {
            const name = ts.field(node, "name").?;
            try s.add(l.a, ts.text(l.src, name), .for_, node, name);
        } else if (std.mem.eql(u8, k, "bind_pattern")) {
            try s.add(l.a, varName(ts.text(l.src, node)), .pattern, node, node);
            return;
        } else if (std.mem.eql(u8, k, "rest_pattern")) {
            if (ts.childCount(node) > 1) try s.add(l.a, varName(ts.text(l.src, ts.child(node, 1))), .pattern, node, ts.child(node, 1));
            return;
        } else if (std.mem.eql(u8, k, "record_field_pattern")) {
            const key = ts.field(node, "key").?;
            if (ts.is(key, "identifier")) try s.add(l.a, ts.text(l.src, key), .pattern, node, key);
        }
        var i: u32 = 0;
        while (i < ts.childCount(node)) : (i += 1) try l.collect(ts.child(node, i), s);
    }

    /// A function scope: its parameters and implicit names, then its
    /// body's bindings, then the checks over the body.
    fn functionScope(l: *Linter, params: ?c.TSNode, body: c.TSNode, implicit: []const []const u8, parent: *Scope) Error!void {
        const start = if (params) |ps| ts.startByte(ps) else ts.startByte(body);
        const s = try l.newScope(parent, false, start, ts.endByte(body));
        for (implicit) |n| try s.add(l.a, n, .implicit, null, null);
        if (params) |ps| {
            var i: u32 = 0;
            while (i < ts.childCount(ps)) : (i += 1) {
                const p = ts.child(ps, i);
                const name_node = if (ts.is(p, "identifier")) p else if (ts.is(p, "typed_name")) ts.field(p, "name").? else continue;
                const pname = bareName(ts.text(l.src, name_node));
                if (s.find(pname)) |have| if (have.kind == .param) try l.report(p, "parameter `{s}` given twice", .{pname});
                try s.add(l.a, pname, .param, p, name_node);
            }
        }
        try l.collect(body, s);
        try l.check(body, s);
        try l.unused(s);
    }

    fn check(l: *Linter, node: c.TSNode, s: *Scope) Error!void {
        const k = ts.kind(node);
        if (std.mem.eql(u8, k, "let_statement")) try l.letShape(node);
        if (std.mem.eql(u8, k, "def_statement")) {
            const name = ts.text(l.src, ts.field(node, "name").?);
            if (inList(&own_words, name)) {
                try l.report(node, "def: `{s}` is the language's own word and cannot name a function", .{name});
            } else for (mshl.builtin_names) |b| if (std.mem.eql(u8, b, name)) try l.warn(node, "def {s} shadows the builtin `{s}`", .{ name, name });
            return l.functionScope(ts.field(node, "parameters"), ts.field(node, "body").?, &.{"in"}, s);
        }
        if (std.mem.eql(u8, k, "fn_expression")) return l.functionScope(ts.field(node, "parameters"), ts.field(node, "body").?, &.{"in"}, s);
        if (std.mem.eql(u8, k, "lambda_block")) return l.functionScope(null, ts.child(node, 0), &implicit_names, s);
        if (std.mem.eql(u8, k, "bind_pattern") or std.mem.eql(u8, k, "rest_pattern")) return;
        if (std.mem.eql(u8, k, "variable")) return l.use(node, varName(ts.text(l.src, node)), s);
        // `${name.field}` in a string uses `name`; what follows the dot is the value's.
        if (std.mem.eql(u8, k, "interpolation")) return l.use(node, std.mem.sliceTo(ts.text(l.src, ts.child(node, 1)), '.'), s);
        // `-$name` as an argument: the sign and the `$` are one token.
        if (std.mem.eql(u8, k, "negated_argument") and l.src[ts.startByte(node) + 1] == '$') return l.use(node, std.mem.sliceTo(std.mem.trimEnd(u8, ts.text(l.src, ts.child(node, 1)), "?"), '.'), s);
        if (std.mem.eql(u8, k, "string")) try l.bareDollar(node);
        if (std.mem.eql(u8, k, "binary_expression") or std.mem.eql(u8, k, "unary_expression")) try l.spacing(node);
        if (std.mem.eql(u8, k, "command")) {
            // A command naming a `def` in scope refers to it (any other
            // name is the host's, which the lint cannot know).
            const name = ts.field(node, "name").?;
            if (s.resolve(ts.text(l.src, name))) |b| if (b.kind == .def) {
                b.uses += 1;
                try l.refs.append(l.a, .{ .start = ts.startByte(name), .end = ts.endByte(name), .binding = b });
            };
            try l.callShape(node, s);
        }
        if (std.mem.eql(u8, k, "binary_expression")) try l.chained(node);
        if (std.mem.eql(u8, k, "pipeline")) {
            try l.lazyEffects(node, s);
            try l.endless(node);
        }
        if (std.mem.eql(u8, k, "match_expression")) try l.matchArms(node);
        if (std.mem.eql(u8, k, "record")) try l.recordKeys(node);
        var i: u32 = 0;
        while (i < ts.childCount(node)) : (i += 1) try l.check(ts.child(node, i), s);
    }

    /// A pipeline is pulled from its end, so `map` runs its block only
    /// for the items that are asked for. When the block does something
    /// (removes a file, sends a message) and a later stage stops early
    /// (`first`, `find`, `any`, `all`, `take-while`), the something
    /// happens for some items and not the rest: almost never what was
    /// meant. `each` does it for all of them, and `eager` before the
    /// stage that stops has it all done first.
    ///
    /// What "does something" is a list (`effect_names`): the lint
    /// cannot know a host's commands, so it knows the system's. A
    /// function of the file's own is looked into.
    fn lazyEffects(l: *Linter, pipeline: c.TSNode, s: *Scope) Error!void {
        const n = ts.childCount(pipeline);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const stage = ts.child(pipeline, i);
            const verb = stageName(l.src, stage);
            if (!ts.is(stage, "command") or !inList(&block_stages, verb)) continue;
            const what = l.effectIn(stage, s, 0) orelse continue;
            // The stages after it, until one that takes every item.
            var j = i + 1;
            while (j < n) : (j += 1) {
                const later = ts.child(pipeline, j);
                const name = stageName(l.src, later);
                if (name.len == 0) continue; // the `|` between
                if (inList(&stoppers, name)) {
                    try l.warn(stage, "`{s}` runs its block only for the items `{s}` asks for, and this block does something (`{s}`): use `each` to do it for every item, or put `eager` before `{s}`", .{ verb, name, what, name });
                    break;
                }
                if (!inList(&passers, name)) break;
            }
        }
    }

    /// The name of a command in the subtree that does something, if
    /// there is one.
    fn effectIn(l: *Linter, node: c.TSNode, s: *Scope, depth: u32) ?[]const u8 {
        if (ts.is(node, "redirect")) return ">";
        // `$m.tidy …` where `m` is a module: what the module's function
        // does, read from the module's file.
        if (ts.is(node, "call")) if (ts.field(node, "callee")) |callee| {
            if (l.moduleEffect(callee, s)) return ts.text(l.src, callee);
            // `$f …` where `let f = …` is a function, or a module's.
            if (ts.is(callee, "variable")) if (l.letEffect(varName(ts.text(l.src, callee)), s, depth)) return ts.text(l.src, callee);
        };
        if (ts.is(node, "command")) {
            const name = ts.text(l.src, ts.field(node, "name").?);
            if (inList(&effect_names, name)) return name;
            // A function of this file's: what its body does, it does.
            if (depth < 4) if (s.resolve(name)) |b| if (b.kind == .def and b.stmt_end > b.at) {
                const def = c.ts_node_descendant_for_byte_range(l.root, b.at, b.stmt_end);
                if (ts.is(def, "def_statement")) if (ts.field(def, "body")) |body| {
                    if (l.effectIn(body, s, depth + 1) != null) return name;
                };
            };
            // A name bound with `let` to a function is called by it too.
            if (l.letEffect(name, s, depth)) return name;
        }
        var i: u32 = 0;
        while (i < ts.childCount(node)) : (i += 1) {
            if (l.effectIn(ts.child(node, i), s, depth)) |name| return name;
        }
        return null;
    }

    /// Does calling `name` do something, when `name` is bound with
    /// `let` to a function: a module's (`let f = $m.tidy`), or one
    /// written there (`let f = fn [x] { rm $x }`)?
    fn letEffect(l: *Linter, name: []const u8, s: *Scope, depth: u32) bool {
        if (depth >= 4) return false;
        const b = s.resolve(name) orelse return false;
        if (b.kind != .let or b.stmt_end <= b.at) return false;
        const stmt = c.ts_node_descendant_for_byte_range(l.root, b.at, b.stmt_end);
        if (!ts.is(stmt, "let_statement")) return false;
        const value = ts.field(stmt, "value") orelse return false;
        if (ts.is(value, "field_access")) return l.moduleEffect(value, s);
        if (ts.is(value, "fn_expression")) return l.effectIn(value, s, depth + 1) != null;
        return false;
    }

    /// A command's arguments against what is known of it before it
    /// runs: a function of this file's takes as many as it has
    /// parameters, and a builtin what its signature says. Both are
    /// errors where they run. A name the file binds some other way,
    /// and a host's command, are not judged.
    fn callShape(l: *Linter, node: c.TSNode, s: *Scope) Error!void {
        const name = ts.text(l.src, ts.field(node, "name").?);
        var args: [16]c.TSNode = undefined;
        var n: usize = 0;
        var i: u32 = 1;
        while (i < ts.childCount(node)) : (i += 1) {
            const ch = ts.child(node, i);
            if (!ts.isNamed(ch) or ts.is(ch, "unwrap_mark") or ts.is(ch, "comment")) continue;
            if (n == args.len) return;
            args[n] = ch;
            n += 1;
        }
        if (inList(&no_such, name) and s.resolve(name) == null) {
            return l.report(node, "msh has no `{s}`: {s}", .{ name, if (std.mem.eql(u8, name, "return")) "a function answers its last value, and `?` leaves early with an err" else "a loop runs to its end; `take-while`, `find` and `first` stop a pipeline early" });
        }
        if (s.resolve(name)) |b| {
            if (b.kind != .def or b.stmt_end <= b.at) return;
            const def = c.ts_node_descendant_for_byte_range(l.root, b.at, b.stmt_end);
            if (!ts.is(def, "def_statement")) return;
            var want: usize = 0;
            if (ts.field(def, "parameters")) |ps| {
                var j: u32 = 0;
                while (j < ts.childCount(ps)) : (j += 1) {
                    if (ts.isNamed(ts.child(ps, j)) and !ts.is(ts.child(ps, j), "comment")) want += 1;
                }
            }
            if (n != want) try l.report(node, "{s}: {d} argument(s) expected, got {d}", .{ name, want, n });
            return;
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
            return l.report(node, "{s}: {s} expected", .{ name, need.items });
        }
        if (n > sig.params.len and sig.rest == null) return l.report(node, "{s}: {d} argument(s) at most, got {d}", .{ name, sig.params.len, n });
        // A verb that takes its one value from the pipe or as an
        // argument, given both.
        if (n > 0 and sig.params.len == 1 and sig.params[0].optional and
            (std.mem.eql(u8, sig.params[0].name, "value") or std.mem.eql(u8, sig.params[0].name, "text")) and piped(node))
        {
            return l.report(node, "{s}: its value comes down the pipe or as an argument, not both", .{name});
        }
        // A literal that cannot be what the parameter is: text where a
        // count goes, a number where a function goes.
        for (args[0..@min(n, sig.params.len)], sig.params[0..@min(n, sig.params.len)]) |arg, param| {
            const lit = literalKind(l.src, arg) orelse continue;
            const wrong = switch (param.shape) {
                .int => lit == .string and ts.is(arg, "string"),
                .function => true,
                else => false,
            };
            if (wrong) try l.report(arg, "{s}: {s} is {s}, not {s}", .{ name, param.name, std.mem.trim(u8, ts.text(l.src, arg), "\""), if (param.shape == .int) "int" else "function" });
        }
    }

    /// `a < b < c`: a comparison answers a bool, and the language
    /// refuses to compare that against the third.
    fn chained(l: *Linter, node: c.TSNode) Error!void {
        if (!isCompare(l.src, node)) return;
        for ([_]u32{ 0, 2 }) |side| {
            const operand = ts.child(node, side);
            if (ts.is(operand, "binary_expression") and isCompare(l.src, operand)) {
                return l.report(node, "a comparison cannot be chained: write `a < b and b < c`", .{});
            }
        }
    }

    /// `range N` has no end. Bound to a name, shown, sorted or counted
    /// it is asked for whole, which never finishes: it runs to the
    /// shell's bound on a list, or without one until it is stopped.
    /// Nothing is said when a later stage takes only some (`first`,
    /// `take-while`, `find`, `any`, `all`), when the pipeline is what a
    /// function answers (whoever called it may stop it), or when it is
    /// what a `for` walks.
    fn endless(l: *Linter, pipeline: c.TSNode) Error!void {
        const n = ts.childCount(pipeline);
        if (n == 0) return;
        const head = ts.child(pipeline, 0);
        if (!ts.is(head, "command") or !std.mem.eql(u8, stageName(l.src, head), "range")) return;
        var args: u32 = 0;
        var i: u32 = 1;
        while (i < ts.childCount(head)) : (i += 1) {
            if (ts.isNamed(ts.child(head, i)) and !ts.is(ts.child(head, i), "unwrap_mark")) args += 1;
        }
        if (args != 1) return;
        i = 1;
        while (i < n) : (i += 1) {
            const name = stageName(l.src, ts.child(pipeline, i));
            if (name.len == 0) continue; // the `|` between
            if (inList(&stoppers, name)) return;
            if (inList(&passers, name)) continue;
            // What a host's command or a function of the program's does
            // with it is not known here. Any other verb of the language
            // wants every item (`sort`, `len`, `reduce`, `last`), and
            // a `first` after one of those comes too late.
            if (mshl.builtinSignature(name) == null) return;
            return l.warn(head, "`range` with no end is asked for whole here, by `{s}`, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find` before `{s}`", .{ name, name });
        }
        if (handedOn(pipeline)) return;
        try l.warn(head, "`range` with no end is asked for whole here, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find`", .{});
    }

    /// Is `callee` a function of a module (`$m.name`, with `let m = (use
    /// …)` in scope) that does something? The module is read through
    /// `module_loader`; one that cannot be found says nothing.
    fn moduleEffect(l: *Linter, callee: c.TSNode, s: *Scope) bool {
        if (!ts.is(callee, "field_access")) return false;
        const base = ts.child(callee, 0);
        const name_node = ts.field(callee, "field") orelse return false;
        if (!ts.is(base, "variable")) return false;
        const b = s.resolve(varName(ts.text(l.src, base))) orelse return false;
        if (b.kind != .let or b.stmt_end <= b.at) return false;
        const stmt = c.ts_node_descendant_for_byte_range(l.root, b.at, b.stmt_end);
        const module = useOf(l.src, stmt) orelse return false;
        const load = module_loader orelse return false;
        const text = load(l.a, l.path, module) orelse return false;
        const tree = ts.Tree.parse(text) catch return false;
        defer tree.deinit();
        return defDoes(text, tree.root(), ts.text(l.src, name_node), 0);
    }

    /// In a string a variable is `${name}`, braces always. The grammar
    /// reads a `$` without them as text; the interpreter refuses one
    /// that begins a name, and this says so before it runs.
    fn bareDollar(l: *Linter, node: c.TSNode) Error!void {
        var i: u32 = 0;
        while (i < ts.childCount(node)) : (i += 1) {
            const part = ts.child(node, i);
            if (!std.mem.eql(u8, ts.text(l.src, part), "$")) continue;
            const after = ts.endByte(part);
            if (after >= l.src.len) continue;
            const ch = l.src[after];
            if (!std.ascii.isAlphabetic(ch) and ch != '_') continue;
            var end: usize = after;
            while (end < l.src.len and (std.ascii.isAlphanumeric(l.src[end]) or l.src[end] == '_')) end += 1;
            try l.report(part, "in a string a variable is written ${{{s}}}; for a dollar sign, \\$", .{l.src[after..end]});
        }
    }

    /// An operator stands free: a space on each side. The grammar reads
    /// `$a -1` as a subtraction and `- $a` as a negation; the
    /// interpreter reads neither so, and refuses both.
    fn spacing(l: *Linter, node: c.TSNode) Error!void {
        const unary = std.mem.eql(u8, ts.kind(node), "unary_expression");
        const op = ts.child(node, if (unary) 0 else 1);
        const text = ts.text(l.src, op);
        if (std.ascii.isAlphabetic(text[0])) return; // not, and, or, bit-and, shift-left: a word stands apart anyway
        const a = ts.startByte(op);
        const b = ts.endByte(op);
        const space_after = b >= l.src.len or std.ascii.isWhitespace(l.src[b]);
        if (unary) {
            if (space_after) try l.report(op, "`-` goes hard against what it negates: -$x, -(a + b)", .{});
            return;
        }
        const space_before = a == 0 or std.ascii.isWhitespace(l.src[a - 1]);
        if (!space_before or !space_after) try l.report(op, "`{s}` needs a space on each side to be an operator: a {s} b", .{ text, text });
    }

    /// A typed `let name: SHAPE = LITERAL` whose value is a literal and
    /// whose shape is a single primitive type name is checked here, at
    /// lint time: the interpreter would reject it at runtime (shape
    /// matching is by exact kind), so a categorical mismatch is a typo
    /// worth catching without running. Anything less certain — a shape
    /// that is a union, a list, a record, a word, or a reference; a value
    /// that is not a plain literal — is left to the runtime.
    fn letShape(l: *Linter, node: c.TSNode) Error!void {
        var typed: ?c.TSNode = null;
        var i: u32 = 0;
        while (i < ts.childCount(node)) : (i += 1) {
            if (ts.is(ts.child(node, i), "typed_name")) typed = ts.child(node, i);
        }
        const tn = typed orelse return;
        const shape = ts.field(tn, "shape") orelse return;
        const value = ts.field(node, "value") orelse return;
        if (!ts.is(shape, "shape_name")) return; // only single primitives
        const want = ts.text(l.src, shape);
        const lit = literalKind(l.src, value) orelse return; // only plain literals
        if (satisfiesShape(lit, want)) return;
        try l.report(value, "a {s} value cannot be a {s}", .{ @tagName(lit), want });
    }

    fn use(l: *Linter, node: c.TSNode, name: []const u8, s: *Scope) Error!void {
        var cur: ?*Scope = s;
        while (cur) |sc| : (cur = sc.parent) {
            if (sc.find(name)) |b| {
                b.uses += 1;
                try l.refs.append(l.a, .{ .start = ts.startByte(node), .end = ts.endByte(node), .binding = b });
                if (sc == s and b.kind == .let and ts.startByte(node) < b.at) {
                    if (s.parent != null and s.parent.?.find(name) != null) return; // the outer one, until then
                    try l.report(node, "${s} is used before `let {s}`", .{ name, name });
                }
                return;
            }
        }
        try l.report(node, "${s} is not bound anywhere in scope", .{name});
    }

    fn unused(l: *Linter, s: *Scope) Error!void {
        if (s.file_level) return;
        for (s.names.items) |b| {
            if (b.kind != .let or b.uses > 0) continue;
            try l.warn(c.ts_node_descendant_for_byte_range(l.root, b.at, b.at), "let {s} is never used", .{b.name});
        }
    }

    // ------------------------------------------------------------- match

    fn matchArms(l: *Linter, node: c.TSNode) Error!void {
        // With a shape on the subject the arms are checked against it
        // where the match runs; here only the dead arms are reported.
        const shaped = ts.field(node, "shape") != null;
        var catch_all = false;
        var ok_all = false;
        var err_all = false;
        var true_lit = false;
        var false_lit = false;
        var i: u32 = 0;
        while (i < ts.childCount(node)) : (i += 1) {
            const arm = ts.child(node, i);
            if (!ts.is(arm, "match_arm")) continue;
            if (catch_all) {
                try l.report(arm, "unreachable arm: a catch-all arm comes before it", .{});
                continue;
            }
            if (ts.field(arm, "guard") != null) continue;
            const pat = ts.field(arm, "pattern").?;
            if (irrefutable(pat)) catch_all = true;
            if (ts.is(pat, "result_pattern")) {
                const inner = ts.child(pat, 1);
                if (irrefutable(inner)) {
                    if (std.mem.eql(u8, ts.text(l.src, ts.child(pat, 0)), "ok")) ok_all = true else err_all = true;
                }
            }
            if (ts.is(pat, "boolean")) {
                if (std.mem.eql(u8, ts.text(l.src, pat), "true")) true_lit = true else false_lit = true;
            }
        }
        if (shaped or catch_all or (ok_all and err_all) or (true_lit and false_lit)) return;
        if (ok_all) return l.report(node, "match: not exhaustive — no `err _ =>` arm", .{});
        if (err_all) return l.report(node, "match: not exhaustive — no `ok _ =>` arm", .{});
        return l.report(node, "match: not exhaustive — add a `_ =>` arm", .{});
    }

    fn irrefutable(pat: c.TSNode) bool {
        return ts.is(pat, "wildcard_pattern") or ts.is(pat, "bind_pattern");
    }

    // ------------------------------------------------------------ records

    fn recordKeys(l: *Linter, node: c.TSNode) Error!void {
        var seen: std.ArrayList([]const u8) = .empty;
        var i: u32 = 0;
        while (i < ts.childCount(node)) : (i += 1) {
            const f = ts.child(node, i);
            if (!ts.is(f, "record_field")) continue;
            const key = ts.text(l.src, ts.field(f, "key").?);
            for (seen.items) |k| if (std.mem.eql(u8, k, key)) {
                try l.warn(f, "record: `{s}` given twice", .{key});
                break;
            };
            try seen.append(l.a, key);
        }
    }

    /// A unit file, read as init reads it: the unit table's problems,
    /// placed by byte (the table's reading has its own positions, from
    /// the interpreter's lexer), and the session shell's store.
    fn unitKeys(l: *Linter, root: c.TSNode) Error!void {
        const rec = firstRecord(root) orelse return l.report(root, "unit: a record expected", .{});
        const problems = Units.check(l.a, l.src, .{ .session = shared.units.isSessionPath(l.path), .name = shared.units.nameOf(l.path) }) catch return error.OutOfMemory;
        for (problems) |p| {
            var line: u32 = 1;
            var col: u32 = 1;
            for (l.src[0..@min(p.start, l.src.len)]) |ch| {
                if (ch == '\n') {
                    line += 1;
                    col = 1;
                } else col += 1;
            }
            try l.diags.append(l.a, .{
                .line = line,
                .col = col,
                .start = @intCast(p.start),
                .end = @intCast(p.end),
                .severity = if (p.severity == .err) .err else .warn,
                .msg = try std.fmt.allocPrint(l.a, "unit: {s}", .{p.msg}),
            });
        }
        try l.sessionShellStore(rec);
    }

    /// A shell in a session holds the home as its whole filesystem, so the
    /// home's img/ is its only store unless it is handed the system's:
    /// without `{ tag: store, session: true }` it cannot `run` a program,
    /// `use` a module or `install` one (the Terminal, 2026-12-10). A
    /// system shell holds the volume, whose img/ is the system store.
    fn sessionShellStore(l: *Linter, rec: c.TSNode) Error!void {
        if (std.mem.indexOf(u8, l.path, "conf/session/") == null and std.mem.indexOf(u8, l.path, "conf/sessiongui/") == null) return;
        var image: ?c.TSNode = null;
        var give: ?c.TSNode = null;
        var i: u32 = 0;
        while (i < ts.childCount(rec)) : (i += 1) {
            const f = ts.child(rec, i);
            if (!ts.is(f, "record_field")) continue;
            const key = ts.text(l.src, ts.field(f, "key").?);
            if (std.mem.eql(u8, key, "image:")) image = ts.field(f, "value");
            if (std.mem.eql(u8, key, "give:")) give = ts.field(f, "value");
        }
        const img = image orelse return;
        if (!std.mem.eql(u8, ts.text(l.src, img), "shell")) return;
        if (give) |g| if (givesTag(l.src, g, "store")) return;
        try l.warn(img, "unit: a session's shell without the system store cannot run programs: give it `{{ tag: store, session: true }}`", .{});
    }

    /// Whether a give list holds a record whose `tag:` is `tag`.
    fn givesTag(src: []const u8, node: c.TSNode, tag: []const u8) bool {
        if (ts.is(node, "record_field")) {
            const key = ts.text(src, ts.field(node, "key").?);
            if (std.mem.eql(u8, key, "tag:")) {
                if (ts.field(node, "value")) |v| return std.mem.eql(u8, ts.text(src, v), tag);
            }
        }
        var i: u32 = 0;
        while (i < ts.childCount(node)) : (i += 1) {
            if (givesTag(src, ts.child(node, i), tag)) return true;
        }
        return false;
    }

    fn firstRecord(node: c.TSNode) ?c.TSNode {
        if (ts.is(node, "record")) return node;
        var i: u32 = 0;
        while (i < ts.childCount(node)) : (i += 1) {
            const ch = ts.child(node, i);
            if (ts.is(ch, "comment")) continue;
            if (firstRecord(ch)) |r| return r;
        }
        return null;
    }
};

/// Stages that stop before the end of what they are given.
const stoppers = [_][]const u8{ "first", "find", "any", "all", "take-while" };
/// Stages that hand items on one at a time, as `map` does: a stage
/// that stops, after one of these, still stops the `map`.
const passers = [_][]const u8{ "map", "filter", "where", "skip-while", "chunk", "uniq" };
/// The system's commands that change something outside the program.
const effect_names = [_][]const u8{
    "write",      "append",      "save",          "rm",       "mkdir",   "mv",      "ln",
    "send",       "udp-send",    "close",         "note",     "sync",    "start",   "stop",
    "run",        "install",     "notify",        "share",    "unshare", "passwd",  "update",
    "wifi-join",  "wifi-leave",  "wifi-forget",   "net-configure",       "dispatch",
};

/// How the lint reads a module another file uses: `from` is the file
/// being linted, `module` what it wrote after `use`. The command-line
/// tool sets it to look on disk; unset, modules are not looked into.
pub var module_loader: ?*const fn (a: std.mem.Allocator, from: []const u8, module: []const u8) ?[]const u8 = null;

/// What a statement `use`s, if it does: `let m = (use lib/x.msh)`.
fn useOf(src: []const u8, node: c.TSNode) ?[]const u8 {
    if (ts.is(node, "command") and std.mem.eql(u8, ts.text(src, ts.field(node, "name").?), "use")) {
        const arg = ts.field(node, "argument") orelse return null;
        return std.mem.trim(u8, ts.text(src, arg), "\"");
    }
    var i: u32 = 0;
    while (i < ts.childCount(node)) : (i += 1) {
        if (useOf(src, ts.child(node, i))) |m| return m;
    }
    return null;
}

/// Does the module's top-level `def name` do something: call one of
/// `effect_names`, redirect, or call another of the module's own
/// functions that does?
fn defDoes(src: []const u8, root: c.TSNode, name: []const u8, depth: u32) bool {
    var i: u32 = 0;
    while (i < ts.childCount(root)) : (i += 1) {
        const stmt = ts.child(root, i);
        if (!ts.is(stmt, "def_statement")) continue;
        if (!std.mem.eql(u8, ts.text(src, ts.field(stmt, "name").?), name)) continue;
        return doesIn(src, root, ts.field(stmt, "body").?, depth);
    }
    return false;
}

fn doesIn(src: []const u8, root: c.TSNode, node: c.TSNode, depth: u32) bool {
    if (ts.is(node, "redirect")) return true;
    if (ts.is(node, "command")) {
        const name = ts.text(src, ts.field(node, "name").?);
        if (inList(&effect_names, name)) return true;
        if (depth < 4 and defDoes(src, root, name, depth + 1)) return true;
    }
    var i: u32 = 0;
    while (i < ts.childCount(node)) : (i += 1) {
        if (doesIn(src, root, ts.child(node, i), depth)) return true;
    }
    return false;
}

/// A module's file, for the command-line tool. What is written after
/// `use` is a path in the view a program is given, or a bare name the
/// store resolves; on disk the view's top is some folder above the
/// file (`boot/` for `boot/scripts/x.msh`), and the store's modules
/// are `lib/msh/NAME.msh`. So: every folder from the file's own
/// upward, the first where the module is found.
var loader_io: std.Io = undefined;

/// Have modules read from disk (the command-line tool, and the
/// language server, whose files are named by `file://` addresses).
pub fn modulesFromDisk(io: std.Io) void {
    loader_io = io;
    module_loader = loadFromDisk;
}

fn loadFromDisk(a: std.mem.Allocator, from_named: []const u8, module: []const u8) ?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const bare = std.mem.indexOfScalar(u8, module, '/') == null;
    const from = if (std.mem.startsWith(u8, from_named, "file://")) from_named["file://".len..] else from_named;
    var dir: []const u8 = std.fs.path.dirname(from) orelse "";
    while (true) {
        const candidate = (if (bare)
            std.fs.path.join(a, &.{ dir, "lib", "msh", std.fmt.allocPrint(a, "{s}.msh", .{module}) catch return null })
        else
            std.fs.path.join(a, &.{ dir, module })) catch return null;
        if (cwd.readFileAlloc(loader_io, candidate, a, .limited(4 << 20))) |text| return text else |_| {}
        // Above a path given from where the tool was run (`main.msh`,
        // run in its own folder) are that folder's parents.
        if (std.fs.path.isAbsolute(dir)) {
            dir = std.fs.path.dirname(dir) orelse return null;
        } else if (dir.len == 0 or std.mem.endsWith(u8, dir, "..")) {
            if (dir.len >= 8 * 3 - 1) return null; // eight folders up is far enough
            dir = (if (dir.len == 0) a.dupe(u8, "..") else std.fs.path.join(a, &.{ dir, ".." })) catch return null;
        } else dir = std.fs.path.dirname(dir) orelse "";
    }
}

/// Stages that run a block for each item they are asked for.
const block_stages = [_][]const u8{ "map", "filter", "skip-while" };
/// Words a `def` cannot take: the interpreter reads them itself.
const own_words = [_][]const u8{ "let", "def", "if", "for", "while", "true", "false", "null", "nothing", "not", "fn", "match", "try", "shape", "bit-not" };
/// Words of other languages that msh, by decision, does not have.
const no_such = [_][]const u8{ "return", "break", "continue" };

fn isCompare(src: []const u8, node: c.TSNode) bool {
    if (ts.childCount(node) != 3) return false;
    const op = ts.text(src, ts.child(node, 1));
    return inList(&.{ "==", "!=", "<", "<=", ">", ">=" }, op);
}

/// Does this command have something piped to it?
fn piped(node: c.TSNode) bool {
    const parent = c.ts_node_parent(node);
    if (c.ts_node_is_null(parent) or !ts.is(parent, "pipeline")) return false;
    return ts.startByte(ts.child(parent, 0)) != ts.startByte(node);
}

/// Is this pipeline handed on unmade: the last statement of a function
/// (through any `if`, `match` or block it ends in), or what a `for`
/// walks?
fn handedOn(pipeline: c.TSNode) bool {
    var node = pipeline;
    while (true) {
        const parent = c.ts_node_parent(node);
        if (c.ts_node_is_null(parent)) return false;
        const k = ts.kind(parent);
        if (std.mem.eql(u8, k, "for_statement")) {
            const iter = ts.field(parent, "iterable") orelse return false;
            return ts.startByte(iter) <= ts.startByte(pipeline) and ts.endByte(pipeline) <= ts.endByte(iter);
        }
        if (std.mem.eql(u8, k, "paren")) {
            // `(range 0)` as a `for`'s source is walked; anywhere else
            // a bracketed pipeline is a value, made whole.
            const up = c.ts_node_parent(parent);
            if (c.ts_node_is_null(up) or !ts.is(up, "for_statement")) return false;
            node = parent;
            continue;
        }
        if (std.mem.eql(u8, k, "block")) {
            // Last in its block?
            var last: ?c.TSNode = null;
            var i: u32 = 0;
            while (i < ts.childCount(parent)) : (i += 1) {
                if (ts.isNamed(ts.child(parent, i)) and !ts.is(ts.child(parent, i), "comment")) last = ts.child(parent, i);
            }
            if (last == null or ts.startByte(last.?) != ts.startByte(node)) return false;
            const owner = c.ts_node_parent(parent);
            if (c.ts_node_is_null(owner)) return false;
            const ok = ts.kind(owner);
            if (std.mem.eql(u8, ok, "def_statement") or std.mem.eql(u8, ok, "fn_expression") or std.mem.eql(u8, ok, "lambda_block")) return true;
            node = parent;
            continue;
        }
        if (std.mem.eql(u8, k, "if_statement") or std.mem.eql(u8, k, "match_arm") or std.mem.eql(u8, k, "match_expression")) {
            node = parent;
            continue;
        }
        return false;
    }
}

fn inList(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// A pipeline stage's command name; empty for anything else.
fn stageName(src: []const u8, stage: c.TSNode) []const u8 {
    if (ts.is(stage, "where_command")) return "where";
    if (!ts.is(stage, "command")) return "";
    return ts.text(src, ts.field(stage, "name").?);
}

fn varName(v: []const u8) []const u8 {
    return if (v.len > 0 and v[0] == '$') v[1..] else v;
}

/// A bound name's token without the colon an annotation glues to it.
fn bareName(t: []const u8) []const u8 {
    return if (t.len > 0 and t[t.len - 1] == ':') t[0 .. t.len - 1] else t;
}

/// The name a `let` binds: its `name` field, or the one inside its
/// `typed_name`.
/// The static kind of a plain literal value node, or null when the
/// value is anything the lint cannot pin down without running (a
/// command, a variable, an interpolation, an expression).
const Lit = enum {
    int,
    float,
    string,
    bool,
    nothing,
    list,
    record,
};

fn literalKind(src: []const u8, node: c.TSNode) ?Lit {
    const k = ts.kind(node);
    if (std.mem.eql(u8, k, "number")) {
        const t = ts.text(src, node);
        // `0x7e` is an int: its `e` is a digit.
        if (t.len > 2 and t[0] == '0' and (t[1] == 'x' or t[1] == 'X')) return .int;
        // A fraction or an exponent makes a float (size units like `kb`
        // do not); everything else is an integer.
        for (t) |ch| if (ch == '.' or ch == 'e' or ch == 'E') return .float;
        return .int;
    }
    if (std.mem.eql(u8, k, "string") or std.mem.eql(u8, k, "bare_word")) return .string;
    if (std.mem.eql(u8, k, "boolean")) return .bool;
    if (std.mem.eql(u8, k, "null")) return .nothing;
    if (std.mem.eql(u8, k, "list")) return .list;
    if (std.mem.eql(u8, k, "record")) return .record;
    return null;
}

/// Whether a literal of kind `lit` could satisfy the primitive shape
/// named `want` — the runtime matches by exact kind, so this mirrors it.
/// A list literal is allowed for `table` (it may be a list of records);
/// `bytes`, `function`, `result`, `shape` and `handle` have no literal.
fn satisfiesShape(lit: Lit, want: []const u8) bool {
    const is = std.mem.eql;
    if (is(u8, want, "any")) return true;
    if (is(u8, want, "int")) return lit == .int;
    if (is(u8, want, "float")) return lit == .float;
    if (is(u8, want, "string")) return lit == .string;
    if (is(u8, want, "bool")) return lit == .bool;
    if (is(u8, want, "nothing") or is(u8, want, "null")) return lit == .nothing;
    if (is(u8, want, "list")) return lit == .list;
    if (is(u8, want, "record")) return lit == .record;
    if (is(u8, want, "table")) return lit == .list;
    if (is(u8, want, "bytes") or is(u8, want, "function") or is(u8, want, "result") or is(u8, want, "shape")) return false;
    return true; // an unknown name: leave it to the runtime
}

fn boundName(node: c.TSNode) ?c.TSNode {
    if (ts.field(node, "name")) |n| return n;
    var i: u32 = 0;
    while (i < ts.childCount(node)) : (i += 1) {
        const ch = ts.child(node, i);
        if (ts.is(ch, "typed_name")) return ts.field(ch, "name");
    }
    return null;
}


/// What the lint knows about a file: its diagnostics, its scopes with
/// their bindings, and every reference resolved. Everything is in the
/// allocator given to `analyze` (an arena, in practice); the tree is
/// kept for callers that want to look at nodes.
pub const Analysis = struct {
    tree: ts.Tree,
    src: []const u8,
    diags: []Diag,
    scopes: []*Scope,
    refs: []Ref,

    pub fn deinit(an: *Analysis) void {
        an.tree.deinit();
    }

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

/// Analyze `src` (from `path`, which decides whether it is a unit file).
pub fn analyze(a: std.mem.Allocator, path: []const u8, src: []const u8) Error!Analysis {
    const tree = try ts.Tree.parse(src);
    errdefer tree.deinit();
    const root = tree.root();
    var l = Linter{ .a = a, .src = src, .path = path, .root = root };
    const top = try l.newScope(null, true, 0, @intCast(src.len));
    if (c.ts_node_has_error(root)) {
        try l.syntax(root);
    } else {
        for (implicit_names) |n| try top.add(a, n, .implicit, null, null);
        for (script_names) |n| try top.add(a, n, .implicit, null, null);
        try l.collect(root, top);
        try l.check(root, top);
        if (shared.units.isUnitPath(path)) try l.unitKeys(root);
    }
    std.mem.sort(Diag, l.diags.items, {}, struct {
        fn lt(_: void, x: Diag, y: Diag) bool {
            return x.line < y.line or (x.line == y.line and x.col < y.col);
        }
    }.lt);
    return .{ .tree = tree, .src = src, .diags = l.diags.items, .scopes = l.scopes.items, .refs = l.refs.items };
}

/// Lint `src`: the diagnostics in source order.
pub fn lint(a: std.mem.Allocator, path: []const u8, src: []const u8) Error![]Diag {
    var an = try analyze(a, path, src);
    defer an.deinit();
    return an.diags;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    modulesFromDisk(io);
    var files: std.ArrayList([]const u8) = .empty;
    var stdin: ?[]const u8 = null;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--stdin")) {
            stdin = if (it.next()) |n| try a.dupe(u8, n) else "<stdin>";
        } else try files.append(a, try a.dupe(u8, arg));
    }
    if (stdin == null and files.items.len == 0) {
        std.debug.print("usage: mshlint FILE...  |  mshlint --stdin [NAME]\n", .{});
        return 2;
    }
    var wbuf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &wbuf);
    defer w.interface.flush() catch {};
    var count: usize = 0;
    const cwd = std.Io.Dir.cwd();
    if (stdin) |name| {
        var rbuf: [4096]u8 = undefined;
        var reader = std.Io.File.stdin().reader(io, &rbuf);
        const src = try reader.interface.allocRemaining(a, .unlimited);
        count += try emit(&w.interface, name, try lint(a, name, src));
    }
    for (files.items) |path| {
        const src = cwd.readFileAlloc(io, path, a, .limited(16 << 20)) catch {
            try w.interface.print("{s}: cannot read\n", .{path});
            count += 1;
            continue;
        };
        count += try emit(&w.interface, path, try lint(a, path, src));
    }
    return if (count > 0) 1 else 0;
}

fn emit(w: *std.Io.Writer, path: []const u8, diags: []const Diag) !usize {
    for (diags) |d| try w.print("{s}:{d}:{d}: {s}\n", .{ path, d.line, d.col, d.msg });
    return diags.len;
}

// ------------------------------------------------------------------ tests

fn expectDiags(src: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diags = try lint(arena.allocator(), "test.msh", src);
    var got: std.Io.Writer.Allocating = .init(arena.allocator());
    for (diags) |d| try got.writer.print("{d}:{d}: {s}\n", .{ d.line, d.col, d.msg });
    var want: std.Io.Writer.Allocating = .init(arena.allocator());
    for (expected) |e| try want.writer.print("{s}\n", .{e});
    try std.testing.expectEqualStrings(want.written(), got.written());
}

test "clean code says nothing" {
    try expectDiags(
        \\let n = 3
        \\let e: { name: string } = { name: a }
        \\let S = shape [int]
        \\def double [x: int, y] -> int { $x * 2 }
        \\def which [t: dir | file] { match $t: dir | file { dir => 1; file => 2 } }
        \\echo $e.name $S
        \\[1] | check $S
        \\which dir
        \\for f in (ls data) { echo $f.name }
        \\ls | where size > 1kb | map { $it.name } | each { echo "${it}" }
        \\match (stat data) {
        \\  ok $s => echo $s.type
        \\  err $e => echo $e
        \\}
        \\let m = (use scripts/lib.msh)
        \\$m.double $n
        \\
    , &.{});
}

test "typed let: a literal value against a primitive shape, statically" {
    try expectDiags(
        \\let a: int = "hi"
        \\let b: string = 5
        \\let c: float = 5
        \\let d: bytes = "x"
        \\let ok1: int = 5
        \\let ok2: float = 2.5
        \\let ok3: string = hello
        \\let t: table = { a: 1 }
        \\let n: nothing = null
        \\let li: list = 5
        \\let byname: int = $b
        \\let bycmd: int = (len [1])
        \\let sh: [int] = 5
        \\echo $a $b $c $d $ok1 $ok2 $ok3 $t $n $li $byname $bycmd $sh
        \\
    , &.{
        "1:14: a string value cannot be a int",
        "2:17: a int value cannot be a string",
        "3:16: a int value cannot be a float",
        "4:16: a string value cannot be a bytes",
        "8:16: a record value cannot be a table",
        "10:16: a int value cannot be a list",
    });
}
test "unbound and used-before-let" {
    try expectDiags(
        \\echo $nope
        \\echo $x
        \\let x = 1
        \\def f { echo $later }
        \\let later = 2
        \\echo "hi ${who}"
        \\
    , &.{
        "1:6: $nope is not bound anywhere in scope",
        "2:6: $x is used before `let x`",
        "6:10: $who is not bound anywhere in scope",
    });
}

test "unused let inside a function, not at the top" {
    try expectDiags(
        \\let exported = 1
        \\def f [a] {
        \\  let unused = $a
        \\  let used = $a
        \\  echo $used
        \\}
        \\
    , &.{"3:3: let unused is never used"});
}

test "match: the interpreter's exhaustiveness, and dead arms" {
    try expectDiags(
        \\let r = 1
        \\match $r { ok $v => echo $v }
        \\match $r { err $e => echo $e }
        \\match $r { 1 => echo one }
        \\match $r { true => echo t; false => echo f }
        \\match $r { $x if $x > 1 => echo big }
        \\match $r { _ => echo any; 1 => echo one }
        \\
    , &.{
        "2:1: match: not exhaustive — no `err _ =>` arm",
        "3:1: match: not exhaustive — no `ok _ =>` arm",
        "4:1: match: not exhaustive — add a `_ =>` arm",
        "6:1: match: not exhaustive — add a `_ =>` arm",
        "7:27: unreachable arm: a catch-all arm comes before it",
    });
}

test "names with hyphens; operators stand free; a variable in a string wears braces" {
    try expectDiags(
        \\let max-size = 4
        \\def area [box-w, box-h] { $box-w * $box-h }
        \\echo $max-size (area 1 2) "${max-size} of ${max-size}.txt, \\$5, $5"
        \\let neg = -$max-size
        \\let also = -(1 + 2)
        \\let a = $max-size -1
        \\let b = $max-size >2
        \\let d = - $max-size
        \\echo "hi $max-size and $neg"
        \\echo $a $b $d $also -$neg -(1 + 2) $max-size-1
        \\
    , &.{
        "6:19: `-` needs a space on each side to be an operator: a - b",
        "7:19: `>` needs a space on each side to be an operator: a > b",
        "8:9: `-` goes hard against what it negates: -$x, -(a + b)",
        "9:10: in a string a variable is written ${max}; for a dollar sign, \\$",
        "9:24: in a string a variable is written ${neg}; for a dollar sign, \\$",
        "10:36: $max-size-1 is not bound anywhere in scope",
    });
}

test "records: duplicate keys; def shadowing a builtin" {
    try expectDiags(
        \\let r = { a: 1, b: 2, a: 3 }
        \\def map [x] { $x }
        \\
    , &.{
        "1:23: record: `a:` given twice",
        "2:1: def map shadows the builtin `map`",
    });
}

test "unit files: the loader's keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diags = try lint(arena.allocator(), "boot/conf/units/x.msh",
        \\# a unit
        \\{ image: fs, args: 1, give: [{ tag: view, fs: "" }] }
        \\
    );
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqualStrings("unit: `args` is not a key of a unit file (init ignores it); did you mean `arg`?", diags[0].msg);
    try std.testing.expectEqual(@as(u32, 2), diags[0].line);
    try std.testing.expectEqual(@as(u32, 14), diags[0].col);
    // The table's kinds and closed sets: a wrong kind, a word outside
    // its set, a give's key, each a warning or (a refusal) an error.
    const more = try lint(arena.allocator(), "boot/conf/units/x.msh", "{ image: fss, essential: 1, give: [{ tag: viwe, fs: \"\" }] }\n");
    try std.testing.expectEqual(@as(usize, 3), more.len);
    try std.testing.expectEqualStrings("unit: `fss` is not an image in the boot archive (init refuses the unit file); did you mean `fs`?", more[0].msg);
    try std.testing.expect(more[0].severity == .err);
    try std.testing.expectEqualStrings("unit: `essential` takes `true` or `false`; init ignores it", more[1].msg);
    try std.testing.expectEqualStrings("unit: `viwe` is not a capability tag (init does not make this give); did you mean `view`?", more[2].msg);
    const none = try lint(arena.allocator(), "boot/scripts/x.msh", "{ image: fs, args: 1 }\n");
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "a session's shell unit is handed the system store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bad = try lint(arena.allocator(), "boot/conf/sessiongui/terminal.msh", "{ image: shell, give: [{ tag: console, unit: sterm }, { tag: view, fs: \"\" }] }\n");
    try std.testing.expectEqual(@as(usize, 1), bad.len);
    try std.testing.expect(std.mem.indexOf(u8, bad[0].msg, "without the system store") != null);
    const good = try lint(arena.allocator(), "boot/conf/session/msh.msh", "{ image: shell, give: [{ tag: view, fs: \"\" }, { tag: store, session: true }] }\n");
    try std.testing.expectEqual(@as(usize, 0), good.len);
    // A system shell holds the volume, whose img/ is the system's store.
    const system = try lint(arena.allocator(), "boot/conf/units/msh.msh", "{ image: shell, give: [{ tag: view, fs: \"\" }] }\n");
    try std.testing.expectEqual(@as(usize, 0), system.len);
}

test "application metadata unit keys are explicit and required" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const good = try lint(arena.allocator(), "boot/conf/sessiongui/editor.msh", "{ image: medit, app: { name: Editor, description: \"Edit text\", icon: file, window: Editor, dock: true, order: 50 } }\n");
    try std.testing.expectEqual(@as(usize, 0), good.len);
    const bad = try lint(arena.allocator(), "boot/conf/units/editor.msh", "{ image: medit, app: { name: Editor, description: \"Edit text\", icon: file, windo: Editor } }\n");
    try std.testing.expectEqual(@as(usize, 2), bad.len);
    try std.testing.expectEqualStrings("unit: `app` needs `window` (init refuses the unit file without it)", bad[0].msg);
    try std.testing.expectEqualStrings("unit: `windo` is not a key of `app` (init refuses the unit file); did you mean `window`?", bad[1].msg);
}

test "analysis: references resolve, scopes nest, names are visible" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\let x = 1
        \\def double [n] { $n * $x }
        \\double 4
        \\
    ;
    var an = try analyze(a, "t.msh", src);
    defer an.deinit();
    try std.testing.expectEqual(@as(usize, 2), an.scopes.len);
    const use_x = std.mem.lastIndexOf(u8, src, "$x").?;
    const bx = an.refAt(@intCast(use_x)).?;
    try std.testing.expectEqualStrings("x", bx.name);
    try std.testing.expectEqual(@as(u32, 4), bx.name_start); // `let x`
    const call = std.mem.lastIndexOf(u8, src, "double 4").?;
    const bd = an.refAt(@intCast(call)).?;
    try std.testing.expect(bd.kind == .def);
    try std.testing.expect(an.bindingAt(@intCast(std.mem.indexOf(u8, src, "double").?)) == bd);
    const inside = std.mem.indexOf(u8, src, "$n").?;
    const names = try an.visible(a, @intCast(inside));
    var has_n = false;
    for (names) |b| has_n = has_n or std.mem.eql(u8, b.name, "n");
    try std.testing.expect(has_n);
    try std.testing.expect(an.scopeAt(@intCast(inside)).parent != null);
}

test "syntax errors are located" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diags = try lint(arena.allocator(), "t.msh", "let x = (1 + \n");
    try std.testing.expect(diags.len >= 1);
    try std.testing.expect(std.mem.startsWith(u8, diags[0].msg, "syntax error"));
}

test "a map that does something, feeding a stage that stops early" {
    try expectDiags(
        \\let files = (ls data)
        \\$files | map { rm $it.name } | first 5
        \\$files | map { $it.name } | filter { $it != "x" } | map { write $it "" } | find { $it == 1 }
        \\def tidy [f] { rm $f.name; 1 }
        \\$files | map { tidy $it } | take-while { $it == 1 }
        \\$files | map { echo $it.name > out.txt } | any { true }
        \\
    , &.{
        "2:10: `map` runs its block only for the items `first` asks for, and this block does something (`rm`): use `each` to do it for every item, or put `eager` before `first`",
        "3:53: `map` runs its block only for the items `find` asks for, and this block does something (`write`): use `each` to do it for every item, or put `eager` before `find`",
        "5:10: `map` runs its block only for the items `take-while` asks for, and this block does something (`tidy`): use `each` to do it for every item, or put `eager` before `take-while`",
        "6:10: `map` runs its block only for the items `any` asks for, and this block does something (`>`): use `each` to do it for every item, or put `eager` before `any`",
    });
    // Every item is taken, or nothing is done: nothing to say.
    try expectDiags(
        \\let files = (ls data)
        \\$files | map { rm $it.name } | len
        \\$files | map { rm $it.name } | eager | first 5
        \\$files | map { rm $it.name } | sort | first 5
        \\$files | each { rm $it.name }
        \\$files | map { stat $it.name } | first 5
        \\$files | map { $it.size * 2 } | find { $it > 10 }
        \\let all = ($files | map { rm $it.name })
        \\$all | first 5
        \\
    , &.{});
}

test "a map that does something through a module's function" {
    const Fake = struct {
        fn load(_: std.mem.Allocator, from: []const u8, module: []const u8) ?[]const u8 {
            if (!std.mem.eql(u8, from, "test.msh")) return null;
            if (std.mem.eql(u8, module, "scripts/files.msh") or std.mem.eql(u8, module, "files")) return 
            \\def size-of [f] { $f.size }
            \\def tidy [f] { rm $f.name }
            \\def careful [f] { if $f.size > 0 { tidy $f } }
            \\def log [f] { echo $f.name > seen.txt }
            \\
            ;
            return null;
        }
    };
    module_loader = Fake.load;
    defer module_loader = null;
    try expectDiags(
        \\let m = (use scripts/files.msh)
        \\let files = (ls data)
        \\$files | map { $m.tidy $it } | first 5
        \\$files | map { $m.careful $it } | find { $it == 1 }
        \\$files | map { $m.log $it } | any { true }
        \\let lib = (use files)
        \\$files | map { $lib.tidy $it } | first
        \\
    , &.{
        "3:10: `map` runs its block only for the items `first` asks for, and this block does something (`$m.tidy`): use `each` to do it for every item, or put `eager` before `first`",
        "4:10: `map` runs its block only for the items `find` asks for, and this block does something (`$m.careful`): use `each` to do it for every item, or put `eager` before `find`",
        "5:10: `map` runs its block only for the items `any` asks for, and this block does something (`$m.log`): use `each` to do it for every item, or put `eager` before `any`",
        "7:10: `map` runs its block only for the items `first` asks for, and this block does something (`$lib.tidy`): use `each` to do it for every item, or put `eager` before `first`",
    });
    // A function that does nothing, one the module does not have, a
    // module that is not found, a name that is no module: nothing.
    try expectDiags(
        \\let m = (use scripts/files.msh)
        \\let gone = (use scripts/none.msh)
        \\let r = { tidy: 1 }
        \\let files = (ls data)
        \\$files | map { $m.size-of $it } | first 5
        \\$files | map { $m.unknown $it } | first 5
        \\$files | map { $gone.tidy $it } | first 5
        \\$files | map { $r.tidy $it } | first 5
        \\$files | map { $m.tidy $it } | eager | first 5
        \\
    , &.{});
}

test "a call that cannot be right: the file's own functions and the language's verbs" {
    try expectDiags(
        \\def add [a, b] { $a + $b }
        \\def none [] { 1 }
        \\add 1
        \\add 1 2 3
        \\none 5
        \\[1, 2] | first 1 2
        \\[1, 2] | first "two"
        \\[1, 2] | map
        \\[1, 2] | map 5
        \\[1, 2] | reduce { $acc + $it }
        \\"x" | len 3
        \\def twice [a, a] { $a }
        \\def if [x] { $x }
        \\for x in [1] { break }
        \\def early [x] { return $x }
        \\1 < 2 < 3
        \\
    , &.{
        "3:1: add: 2 argument(s) expected, got 1",
        "4:1: add: 2 argument(s) expected, got 3",
        "5:1: none: 0 argument(s) expected, got 1",
        "6:10: first: 1 argument(s) at most, got 2",
        "7:16: first: count is two, not int",
        "8:10: map: f expected",
        "9:14: map: f is 5, not function",
        "10:10: reduce: f expected",
        "11:7: len: its value comes down the pipe or as an argument, not both",
        "12:15: parameter `a` given twice",
        "13:1: def: `if` is the language's own word and cannot name a function",
        "14:16: msh has no `break`: a loop runs to its end; `take-while`, `find` and `first` stop a pipeline early",
        "15:17: msh has no `return`: a function answers its last value, and `?` leaves early with an err",
        "16:1: a comparison cannot be chained: write `a < b and b < c`",
    });
    // Right, or not for the lint to say.
    try expectDiags(
        \\def add [a, b] { $a + $b }
        \\def return [x] { $x }
        \\let f = fn [x] { $x }
        \\add 1 2
        \\return 5
        \\f 1 2 3
        \\[1, 2] | first
        \\[1, 2] | first 2
        \\[1, 2] | map { $it }
        \\[1, 2] | map $f
        \\[1, 2] | reduce 0 { $acc + $it }
        \\len "x"
        \\"x" | len
        \\echo a b c d
        \\range 0 3
        \\(1 < 2) == (2 < 3)
        \\1 < 2 and 2 < 3
        \\some-host-command 1 2 3
        \\
    , &.{});
}

test "a range with no end, asked for whole" {
    try expectDiags(
        \\range 0
        \\let all = (range 0 | map { $it * 2 })
        \\range 0 | filter { $it > 3 } | len
        \\range 0 | sort | first 3
        \\def count-up [] { range 0 | len }
        \\
    , &.{
        "1:1: `range` with no end is asked for whole here, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find`",
        "2:12: `range` with no end is asked for whole here, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find`",
        "3:1: `range` with no end is asked for whole here, by `len`, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find` before `len`",
        "4:1: `range` with no end is asked for whole here, by `sort`, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find` before `sort`",
        "5:19: `range` with no end is asked for whole here, by `len`, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find` before `len`",
    });
    try expectDiags(
        \\range 0 5
        \\range 0 | map { $it * 2 } | first 3
        \\range 0 | take-while { $it < 5 } | len
        \\range 0 | chunk 4 | uniq | find { true }
        \\def evens [] { range 0 | filter { $it % 2 == 0 } }
        \\def pick [n] { if $n > 0 { range 0 | map { $it + $n } } else { range 0 } }
        \\for i in (range 0) { echo $i }
        \\for i in (range 0 | map { $it * 2 }) { echo $i }
        \\range 0 | my-stage
        \\
    , &.{});
}

test "a block that does something, in any stage that runs one, and through a name" {
    const Fake = struct {
        fn load(_: std.mem.Allocator, _: []const u8, module: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, module, "files")) return "def tidy [f] { rm $f.name }\ndef size-of [f] { $f.size }\n";
            return null;
        }
    };
    module_loader = Fake.load;
    defer module_loader = null;
    try expectDiags(
        \\let files = (ls data)
        \\$files | filter { rm $it.name; true } | first
        \\$files | skip-while { note $it.name; false } | find { true }
        \\let m = (use files)
        \\let tidy = $m.tidy
        \\let wipe = fn [f] { write $f.name "" }
        \\let size = $m.size-of
        \\$files | map { $tidy $it } | first 2
        \\$files | map { tidy $it } | first 2
        \\$files | map { $wipe $it } | any { true }
        \\$files | map { $size $it } | first 2
        \\
    , &.{
        "2:10: `filter` runs its block only for the items `first` asks for, and this block does something (`rm`): use `each` to do it for every item, or put `eager` before `first`",
        "3:10: `skip-while` runs its block only for the items `find` asks for, and this block does something (`note`): use `each` to do it for every item, or put `eager` before `find`",
        "8:10: `map` runs its block only for the items `first` asks for, and this block does something (`$tidy`): use `each` to do it for every item, or put `eager` before `first`",
        "9:10: `map` runs its block only for the items `first` asks for, and this block does something (`tidy`): use `each` to do it for every item, or put `eager` before `first`",
        "10:10: `map` runs its block only for the items `any` asks for, and this block does something (`$wipe`): use `each` to do it for every item, or put `eager` before `any`",
    });
}
