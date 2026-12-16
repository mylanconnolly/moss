//! mshl — the msh language: a small structured shell language in the
//! spirit of the OS. Pipelines carry VALUES (records and tables), never
//! bytes to be re-parsed; text exists only when a value is rendered for a
//! human. Pure and freestanding-safe: the interpreter takes allocators
//! and a host callback for environment commands (files, domains, the
//! fabric), and every language feature is tested here on the host.
//!
//! Grammar (small and regular, by design):
//!   program  := stmt (';' | newline)*
//!   stmt     := 'let' name '=' expr | 'def' name ['[' params ']'] block
//!             | 'if' expr block ['else' (block|if)] | 'for' name 'in' expr block
//!             | 'while' expr block | pipeline
//!   pipeline := stage ('|' stage)* ['>' word]        ('>' = '| save word')
//!   stage    := name arg* ['?'] | '$'var arg+ ['?'] | expr
//!   arg      := word | string | '$'var | '(' pipeline ')' | '[' list ']'
//!             | record | block                        (a block argument is a
//!                                                      function of `$it`)
//!   expr     := or; or := and ('or' and)*; and := not ('and' not)*
//!   not      := 'not' not | cmp; cmp := add (op add)?; add/mul as usual;
//!   unary    := '-'postfix | postfix               (the '-' glued on)
//!   primary  := number[unit] | string | '$'var | word | '(' pipeline ')'
//!             | '[' expr,* ']' | record | block | 'true' | 'false' | 'null'
//!             | 'fn' ['[' params ']'] block | 'match' expr '{' arm* '}'
//!             | 'try' (block | primary)
//!             | 'if' expr block ['else' (block|if)]   (a value: the
//!                                                      branch taken's)
//!   postfix  := primary ('.' name | '.' index)* ['?']
//!   record   := '{' (word ':' expr (',' | newline)*)* '}'   (a '{' followed
//!               by `word:` is a record; otherwise it is a block)
//!   arm      := pattern ['if' expr] '=>' (block | stmt)
//!   pattern  := '_' | '$'name | literal | word | 'ok' pattern | 'err' pattern
//!             | '[' pattern,* ['..' ['$'name]] ']'
//!             | '{' (word ':' pattern | word),* '}'
//! Inside `where`, a bare word naming a column of the current row is that
//! column; elsewhere a bare word is a string. Strings interpolate
//! "${var}" and "${var.field.0}", in braces always: a bare `$name` in a
//! string is refused, so no string reads one way with them and another
//! without.
//!
//! A NAME (a variable's, a parameter's) is letters, digits and `_`, and
//! may have a `-` inside it where a letter or digit follows: `$a-2` is
//! one name. So an OPERATOR stands free, a space on each side, the
//! comparisons as well as the arithmetic: `$a - 2`. One glued to a
//! value (`$a*2`, `$a >2`, `(1)-(2)`) is refused by name, never read as
//! a word or an argument. A `-` hard against a `$` or a `(` with
//! nothing glued before it is the negative of what follows (`-$a`,
//! `-(1 + 2)`), as one hard against digits is a negative number. And a
//! statement ends at `;`, a new line or `}`: `let b = $a -1` was two.
//!
//! TYPES are strong and dynamic: nothing, bool, int, string (UTF-8, `len`
//! in code points), bytes, list, record, table, function, result. Nothing
//! coerces: conditions take bools, `==` and `<` take matching types, and
//! a mismatch is a typed error, never a silent false.
//!
//! A PIPELINE is pulled from its end. `range`, `map`, `filter`, `where`,
//! `take-while`, `skip-while` and `first N` answer a list still to be
//! made (a recipe: `Seq`), and what wants items walks it one at a
//! time; it is made whole, once, when it stops being piped (a `let`, a
//! literal, an argument, the prompt). `each` walks all of it for what
//! is done; `eager` makes it there and then.
//!
//! FAILURE is a value: `ok v` / `err e` results, unwrapped with `?` (which
//! returns the `err` from the enclosing function) or taken apart by an
//! exhaustive `match`; `try { … }` turns a failing command into an `err`.
//!
//! MEMORY: values are immutable, so nothing old points at anything
//! new. A line's memory is the host's to reset; inside it a call, and
//! a turn of a loop, takes its temporaries from a stack and gives them
//! back when it ends, its answer (or the names the turn bound) copied
//! out first. What a `let` or `def` binds at the prompt (or in a
//! module) escapes into a counted BOX, dropped when the name is rebound
//! or its scope dies — exact reference counts, no tracing. A function is
//! a closure: its tree and a snapshot of the enclosing function's locals
//! it uses, plus a reference to the scope it was defined in, which it
//! reads by name when it runs (so functions call each other by name).
//! `use path` evaluates a file in a scope of its own and hands back its
//! bindings as a record: a module.
//!
//! DATA FILES (unit files, config) are the literal subset of the same
//! syntax — numbers with units, strings, bare words, true/false/null,
//! lists, records, comments — parsed by `parseData`, which accepts
//! literals and nothing else: no commands, no variables, no evaluation.
//! A `.msh` file is a program or a record depending only on which entry
//! point reads it.

const std = @import("std");
const debug_build = @import("builtin").mode == .Debug;
const json = @import("json.zig");
const calc = @import("calc.zig");

pub const Value = union(enum) {
    nothing,
    bool: bool,
    int: i64,
    float: f64,
    /// An exact number (lib/calc.zig): a fraction of whole numbers of
    /// any size, or one times π, a root, a power of e or a logarithm,
    /// or an expression of those worked out to as many digits as are
    /// asked for. Kept flat (`calc.flatten`): bytes with no pointer in
    /// them, so it is copied and lifted as text is. Made by `exact`.
    exact: []const u8,
    str: []const u8,
    bytes: []const u8,
    list: []const Value,
    record: Record,
    table: Table,
    func: *const Closure,
    result: *const Result,
    /// A capability the host holds on the program's behalf (a socket,
    /// a listener): counted like a function, released — the host's
    /// `drop` runs — when the last value naming it is gone.
    handle: *const Handle,
    /// A shape (`shape { name: string }`): what a value must look like,
    /// as a value — bound to a name, passed to `check`, kept in a
    /// signature.
    shape: *const Shape,
    /// A list not yet made: where its items come from and what is done
    /// to each, worked out one at a time when something asks (see
    /// `Seq`). To a program it is a list, and `type` says so.
    seq: *const Seq,

    pub fn typeName(v: Value) []const u8 {
        return switch (v) {
            .seq => "list",
            .nothing => "nothing",
            .bool => "bool",
            .int => "int",
            .float => "float",
            .exact => "exact",
            .str => "string",
            .bytes => "bytes",
            .list => "list",
            .record => "record",
            .table => "table",
            .func => "function",
            .result => "result",
            .handle => |h| h.kind,
            .shape => "shape",
        };
    }

    /// For hosts reading flags out of data files: `true`, and nothing
    /// else, is true (no coercion here either).
    pub fn asBool(v: Value) bool {
        return v == .bool and v.bool;
    }

    /// Scalars live inline in a binding; everything else needs a box.
    fn isScalar(v: Value) bool {
        return switch (v) {
            .nothing, .bool, .int, .float => true,
            else => false,
        };
    }

    /// The literal subset: what a data file can hold.
    pub fn isData(v: Value) bool {
        return switch (v) {
            .nothing, .bool, .int, .str, .exact => true,
            .float => |f| std.math.isFinite(f),
            .bytes, .func, .result, .handle, .shape, .seq => false,
            .list => |l| for (l) |x| {
                if (!x.isData()) break false;
            } else true,
            .record => |r| for (r.vals) |x| {
                if (!x.isData()) break false;
            } else true,
            .table => |t| for (t.rows) |row| {
                for (row) |x| if (!x.isData()) break;
            } else true,
        };
    }
};

pub const Record = struct {
    keys: []const []const u8,
    vals: []const Value,

    pub fn get(r: Record, key: []const u8) ?Value {
        for (r.keys, r.vals) |k, v| {
            if (std.mem.eql(u8, k, key)) return v;
        }
        return null;
    }
};

/// Something a host supplies items from as they are asked for; `arg`
/// is whatever the host said names it (a path, a connection).
///
/// A text that can be read from any place in it (a file) gives `read`,
/// for `Interp.linesOf`: it fills `buf` with what lies `off` bytes in
/// and answers how much that was, 0 at the end. The interpreter cuts
/// the lines. Nothing is kept open between calls, so a walk given up
/// half way leaves nothing behind, and walking twice reads twice.
///
/// What can only be read onward (a connection) gives `next`, for
/// `Interp.itemsFrom`: the next item, made in `it.arena`, or null at
/// the end. Whatever it has taken in beyond that item is the host's to
/// keep for the next call, since nobody can ask for it again.
pub const Source = struct {
    ctx: *anyopaque,
    read: ?*const fn (ctx: *anyopaque, it: *Interp, arg: Value, off: u64, buf: []u8) Error!usize = null,
    next: ?*const fn (ctx: *anyopaque, it: *Interp, arg: Value) Error!?Value = null,
};

/// A list as a recipe: a source and the steps laid over it. Nothing in
/// it changes when it is walked (where a walk has got to is the
/// walker's, an `Interp.Iter`), so it is a value like any other and
/// walking it twice does the work twice.
pub const Seq = union(enum) {
    /// `range FROM [TO]`: the ints from one up to, not including, the
    /// other; without the other, without end.
    range: struct { lo: i64, hi: ?i64 },
    map: Stage,
    filter: Stage,
    /// `where` over a list still to be made: its condition as a
    /// function, with the item's fields readable by their bare names.
    where: Stage,
    take_while: Stage,
    skip_while: Stage,
    /// `first N`.
    take: struct { src: Value, n: usize },
    /// `uniq`: each item the first time it is met.
    uniq: struct { src: Value },
    /// `sort`, and `sort-by COLUMN` (`key` is the column's name, or
    /// nothing): every item is needed before the first can be given,
    /// unless only the first few are wanted (`sort | first N`).
    sort: struct { src: Value, key: Value, desc: bool },
    /// `chunk N`: the items N at a time, each lot a list.
    chunk: struct { src: Value, n: usize },
    /// The lines of a text the host reads a piece at a time (a file):
    /// no more of it is in memory than the piece being read.
    lines: Supplied,
    /// Items the host hands over one at a time (a connection's lines).
    items: Supplied,

    pub const Supplied = struct { from: *const Source, arg: Value };

    pub const Stage = struct { src: Value, f: Value };

    /// The values it holds: what it draws from, and its function.
    fn parts(s: *const Seq) [2]Value {
        return switch (s.*) {
            .range => .{ .nothing, .nothing },
            .map, .filter, .where, .take_while, .skip_while => |st| .{ st.src, st.f },
            .take => |t| .{ t.src, .nothing },
            .chunk => |t| .{ t.src, .nothing },
            .uniq => |t| .{ t.src, .nothing },
            .sort => |t| .{ t.src, t.key },
            .lines, .items => |l| .{ l.arg, .nothing },
        };
    }

    /// The same recipe over other values.
    fn with(s: *const Seq, src: Value, f: Value) Seq {
        return switch (s.*) {
            .range => s.*,
            .map => .{ .map = .{ .src = src, .f = f } },
            .filter => .{ .filter = .{ .src = src, .f = f } },
            .where => .{ .where = .{ .src = src, .f = f } },
            .take_while => .{ .take_while = .{ .src = src, .f = f } },
            .skip_while => .{ .skip_while = .{ .src = src, .f = f } },
            .take => |t| .{ .take = .{ .src = src, .n = t.n } },
            .chunk => |t| .{ .chunk = .{ .src = src, .n = t.n } },
            .uniq => .{ .uniq = .{ .src = src } },
            .sort => |t| .{ .sort = .{ .src = src, .key = f, .desc = t.desc } },
            .lines => |l| .{ .lines = .{ .from = l.from, .arg = src } },
            .items => |l| .{ .items = .{ .from = l.from, .arg = src } },
        };
    }
};

/// Uniform rows: every row has one Value per column.
pub const Table = struct {
    cols: []const []const u8,
    rows: []const []const Value,

    pub fn col(t: Table, name: []const u8) ?usize {
        for (t.cols, 0..) |c, i| {
            if (std.mem.eql(u8, c, name)) return i;
        }
        return null;
    }

    pub fn row(t: Table, i: usize) Record {
        return .{ .keys = t.cols, .vals = t.rows[i] };
    }
};

/// `ok v` or `err e`.
pub const Result = struct { ok: bool, val: Value };

/// A shape: what a value must look like. Structural and optional —
/// `{ name: string, size: int }` admits any record with those fields,
/// `dir | file` any of those words (an enumeration), `[int]` a list
/// (or table) of ints, `ok int | err string` a result. Written after a
/// `let name:`, a parameter, a `->`, a `match subject:`, or the word
/// `shape`; checked where it runs, never before (there is no static
/// checker), and at a boundary by `check` and by a host's signature.
pub const Shape = union(enum) {
    any,
    nothing,
    bool,
    int,
    float,
    exact,
    string,
    bytes,
    list,
    record,
    table,
    function,
    result,
    shape,
    handle,
    /// A handle of one kind: `handle socket`.
    kind: []const u8,
    /// Exactly this string, written as a bare word (or quoted): one
    /// member of an enumeration.
    word: []const u8,
    /// `[S]`: a list, or a table, whose every item is an S.
    list_of: *const Shape,
    /// `{ k: S, … }`: a record with at least these fields.
    record_of: []const Field,
    /// `ok S`, `err S`: a result of that side.
    ok: *const Shape,
    err: *const Shape,
    /// `S | S`: any of them.
    one_of: []const Shape,
    /// `$name`: a shape bound in scope, looked up where the annotation
    /// runs (a shape *value* never holds one: `shape` resolves them).
    ref: []const u8,

    pub const Field = struct { key: []const u8, shape: Shape };

    /// Render as it is written.
    pub fn write(s: Shape, a: std.mem.Allocator, out: *std.ArrayList(u8)) Error!void {
        switch (s) {
            .any, .nothing, .bool, .int, .float, .exact, .string, .bytes, .list, .record, .table, .function, .result, .shape, .handle => try out.appendSlice(a, @tagName(s)),
            .kind => |k| {
                try out.appendSlice(a, "handle ");
                try out.appendSlice(a, k);
            },
            .word => |w| {
                // A word spelt like a type name is quoted, or it would
                // read back as the type.
                if (Parser.isShapeKeyword(w)) {
                    try out.append(a, '"');
                    try out.appendSlice(a, w);
                    try out.append(a, '"');
                } else if (std.mem.eql(u8, w, "true") or std.mem.eql(u8, w, "false") or std.mem.eql(u8, w, "null") or std.mem.eql(u8, w, "nothing")) {
                    try out.appendSlice(a, w); // words in a shape, and read back as such
                } else try writeStr(w, a, out);
            },
            .list_of => |inner| {
                try out.append(a, '[');
                try inner.write(a, out);
                try out.append(a, ']');
            },
            .record_of => |fields| {
                if (fields.len == 0) return out.appendSlice(a, "{}");
                try out.appendSlice(a, "{ ");
                for (fields, 0..) |f, i| {
                    if (i > 0) try out.appendSlice(a, ", ");
                    try out.appendSlice(a, f.key);
                    try out.appendSlice(a, ": ");
                    try f.shape.write(a, out);
                }
                try out.appendSlice(a, " }");
            },
            .ok, .err => |inner| {
                try out.appendSlice(a, if (s == .ok) "ok " else "err ");
                if (inner.* == .one_of) try out.append(a, '(');
                try inner.write(a, out);
                if (inner.* == .one_of) try out.append(a, ')');
            },
            .one_of => |alts| for (alts, 0..) |alt, i| {
                if (i > 0) try out.appendSlice(a, " | ");
                try alt.write(a, out);
            },
            .ref => |name| {
                try out.append(a, '$');
                try out.appendSlice(a, name);
            },
        }
    }

    pub fn text(s: Shape, a: std.mem.Allocator) Error![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        try s.write(a, &buf);
        return buf.items;
    }
};

/// One argument of a host command, in its signature.
pub const Param = struct { name: []const u8, shape: Shape = .any, optional: bool = false };

/// What a command takes from the pipeline.
pub const Input = union(enum) { none, optional: Shape, required: Shape };

/// A host command's signature: its arguments, its input, its answer.
/// The interpreter checks the arguments and the input before the call
/// and the answer after it, so a pipeline's mistake is a typed error at
/// the boundary — never a value that is silently wrong — and a host's
/// slip is reported as its own. Hosts derive shapes from the protocol
/// types they answer with (`shapeOf`), so the two cannot drift.
pub const Signature = struct {
    params: []const Param = &.{},
    /// Arguments past `params` are allowed, each of this shape.
    rest: ?Shape = null,
    input: Input = .none,
    ret: Shape = .any,
};

/// `ok OK | err ERR`: the shape of a command whose outcome the world
/// decides.
pub fn resultShape(comptime ok_shape: Shape, comptime err_shape: Shape) Shape {
    comptime {
        const o = ok_shape;
        const e = err_shape;
        const alts = [_]Shape{ .{ .ok = &o }, .{ .err = &e } };
        return .{ .one_of = &alts };
    }
}

/// The shape of a Zig type: a struct is a record of its fields, an
/// enum a choice of its tags as words, a slice a list (`[]const u8` a
/// string), an optional the shape or nothing. With `toValue` on the
/// same type, a host's answer and its declared shape come from one
/// definition — the protocol's.
pub fn shapeOf(comptime T: type) Shape {
    comptime {
        if (T == Value) return .any;
        switch (@typeInfo(T)) {
            .bool => return .bool,
            .int, .comptime_int => return .int,
            .float, .comptime_float => return .float,
            .void => return .nothing,
            .optional => |o| {
                const alts = [_]Shape{ shapeOf(o.child), .nothing };
                return .{ .one_of = &alts };
            },
            .@"enum" => |e| {
                var alts: [e.fields.len]Shape = undefined;
                for (e.fields, 0..) |f, i| alts[i] = .{ .word = f.name };
                const done = alts;
                return .{ .one_of = &done };
            },
            .@"struct" => |s| {
                var fields: [s.fields.len]Shape.Field = undefined;
                for (s.fields, 0..) |f, i| fields[i] = .{ .key = f.name, .shape = shapeOf(f.type) };
                const done = fields;
                return .{ .record_of = &done };
            },
            .pointer => |p| {
                if (p.size == .one) return shapeOf(p.child);
                if (p.size != .slice) @compileError("no shape for " ++ @typeName(T));
                if (p.child == u8) return .string;
                const inner = shapeOf(p.child);
                return .{ .list_of = &inner };
            },
            .array => |arr| {
                if (arr.child == u8) return .string;
                const inner = shapeOf(arr.child);
                return .{ .list_of = &inner };
            },
            else => @compileError("no shape for " ++ @typeName(T)),
        }
    }
}

/// A Zig value as an mshl value, by the same rules as `shapeOf`: a
/// struct is a record (its field names the keys), an enum its tag as a
/// word, a slice a list, an optional nothing or the value. Text is
/// copied (a host's buffer is reused by its next call).
pub fn toValue(a: std.mem.Allocator, x: anytype) Error!Value {
    const T = @TypeOf(x);
    if (T == Value) return x;
    switch (@typeInfo(T)) {
        .bool => return .{ .bool = x },
        .int, .comptime_int => return .{ .int = @intCast(x) },
        .float, .comptime_float => return .{ .float = @floatCast(x) },
        .void, .null => return .nothing,
        .optional => return if (x) |v| try toValue(a, v) else .nothing,
        .@"enum" => return .{ .str = @tagName(x) },
        .@"struct" => |s| {
            const keys = try a.alloc([]const u8, s.fields.len);
            const vals = try a.alloc(Value, s.fields.len);
            inline for (s.fields, 0..) |f, i| {
                keys[i] = f.name;
                vals[i] = try toValue(a, @field(x, f.name));
            }
            return .{ .record = .{ .keys = keys, .vals = vals } };
        },
        .pointer => |p| {
            if (p.size == .one) {
                // A pointer to an array (a string literal) is a slice; going
                // through `x.*` instead re-enters here as `x[0..]`, forever.
                if (@typeInfo(p.child) == .array) return toValue(a, @as([]const @typeInfo(p.child).array.child, x));
                return toValue(a, x.*);
            }
            if (p.size != .slice) @compileError("no value for " ++ @typeName(T));
            if (p.child == u8) return .{ .str = try a.dupe(u8, x) };
            const items = try a.alloc(Value, x.len);
            for (x, 0..) |item, i| items[i] = try toValue(a, item);
            return tableize(a, .{ .list = items });
        },
        .array => |arr| return toValue(a, @as([]const arr.child, &x)),
        else => @compileError("no value for " ++ @typeName(T)),
    }
}

/// A function value. Lives in its own box (its tree, parameter names,
/// captured locals); `scope` is what it sees by name when it runs.
pub const Closure = struct {
    box: *Box,
    name: []const u8,
    params: []const []const u8,
    /// A shape per parameter (null: any), and for what it returns.
    param_shapes: []const ?Shape,
    ret: ?Shape,
    body: *Node,
    /// The body's source text, for hosts that ship a function elsewhere
    /// (a remote stage runs it with only `$in`; no captures cross).
    src: []const u8,
    captures: []const Capture,
    scope: *Scope,
    /// A block written as an argument: binds `$it` (and `$acc`) by name.
    implicit: bool,
};

const Capture = struct { name: []const u8, value: Value };

/// A host-held capability as a value. `kind` names it for the human
/// and for `type`; `id` is the host's number for it; `drop` is called
/// once, when its box is freed, unless the host closed it first.
pub const Handle = struct {
    box: *Box,
    kind: []const u8,
    id: u64,
    ctx: *anyopaque,
    drop: *const fn (ctx: *anyopaque, kind: []const u8, id: u64) void,
    closed: bool = false,
};

/// Counted storage for one escaping value: an arena that holds it (and,
/// for a function, the closure) and a count of the bindings and values
/// that reference it. Dropped to zero, it waits on the interpreter's
/// dead list until the top-level statement ends — nothing evaluated in
/// that statement can still be looking at it then.
pub const Box = struct {
    rc: usize,
    arena: BoxArena,
    value: Value,
    next_dead: ?*Box = null,
    dead: bool = false,
    /// When it was made, by the interpreter's count: a call or a turn
    /// of a loop that ends frees the boxes made during it that nothing
    /// holds (see `Interp.pickDead`).
    born: u64 = 0,
    /// Working memory for a walk (what `uniq` has met), not a value:
    /// its blocks are the line's, nothing points into it, and it is
    /// forgotten, not freed, if the line's memory is reset first.
    scratch: bool = false,
};

/// A box's own memory: blocks from the heap, filled from the front and
/// freed together. It is the interpreter's own and not the standard
/// arena because it has to answer one question that one cannot: is this
/// address inside it? A value can point into a function's box (at a
/// string written in its body, at something it captured), and before
/// such a box is freed early those values are copied out of it.
pub const BoxArena = struct {
    heap: std.mem.Allocator,
    first: ?*Block = null,
    /// Bytes of the first block in use, its header included.
    used: usize = 0,
    /// The most a block grows to by doubling (one asked for whole can
    /// be larger), and whether every block is a power of two in size,
    /// as `Pieces` wants them.
    cap: usize = 4096,
    pow2: bool = false,

    const Block = struct { next: ?*Block, len: usize };
    const block_align = 16;
    const header = std.mem.alignForward(usize, @sizeOf(Block), block_align);

    pub fn init(heap: std.mem.Allocator) BoxArena {
        return .{ .heap = heap };
    }

    pub fn deinit(a: BoxArena) void {
        var it = a.first;
        while (it) |b| {
            it = b.next;
            const bytes: [*]align(block_align) u8 = @ptrCast(@alignCast(b));
            a.heap.free(bytes[0..b.len]);
        }
    }

    fn has(a: *const BoxArena, addr: usize) bool {
        var it = a.first;
        while (it) |b| : (it = b.next) {
            if (addr >= @intFromPtr(b) and addr < @intFromPtr(b) + b.len) return true;
        }
        return false;
    }

    pub fn allocator(a: *BoxArena) std.mem.Allocator {
        return .{ .ptr = a, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const a: *BoxArena = @ptrCast(@alignCast(ctx));
        if (a.first) |b| {
            const at = alignment.forward(@intFromPtr(b) + a.used) - @intFromPtr(b);
            if (at + len <= b.len) {
                a.used = at + len;
                return @as([*]u8, @ptrCast(b)) + at;
            }
        }
        // A new block: the first fits one chunk of the hosts' pool, and
        // each is twice the last until a page.
        const pad = if (alignment.toByteUnits() > block_align) alignment.toByteUnits() else 0;
        const grown = if (a.first) |b| @min(b.len * 2, a.cap) else 256;
        var size = @max(grown, header + pad + len);
        if (a.pow2) size = std.math.ceilPowerOfTwo(usize, size) catch return null;
        const bytes = a.heap.alignedAlloc(u8, .fromByteUnits(block_align), size) catch return null;
        const b: *Block = @ptrCast(bytes.ptr);
        b.* = .{ .next = a.first, .len = size };
        a.first = b;
        const at = alignment.forward(@intFromPtr(b) + header) - @intFromPtr(b);
        a.used = at + len;
        return bytes.ptr + at;
    }

    fn resize(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        const a: *BoxArena = @ptrCast(@alignCast(ctx));
        const b = a.first orelse return false;
        const start = @intFromPtr(memory.ptr) -% @intFromPtr(b);
        if (start >= b.len or start + memory.len != a.used) return new_len <= memory.len;
        if (start + new_len > b.len) return false;
        a.used = start + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        const a: *BoxArena = @ptrCast(@alignCast(ctx));
        const b = a.first orelse return;
        const start = @intFromPtr(memory.ptr) -% @intFromPtr(b);
        if (start < b.len and start + memory.len == a.used) a.used = start;
    }
};

/// Blocks of the line's memory that are handed back and used again:
/// where a walk's working memory comes from. The line's allocator
/// gives nothing back (a fixed buffer), so a block that is done with
/// is kept here for the next that asks for one its size. Every block
/// is a power of two, so a size has few classes and a block is used
/// again by exactly what fits it.
const Pieces = struct {
    from: std.mem.Allocator = undefined,
    spare: std.ArrayList([]align(BoxArena.block_align) u8) = .empty,

    fn allocator(p: *Pieces) std.mem.Allocator {
        return .{ .ptr = p, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{ .alloc = alloc, .resize = noResize, .remap = noRemap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const p: *Pieces = @ptrCast(@alignCast(ctx));
        if (alignment.toByteUnits() > BoxArena.block_align) return null;
        for (p.spare.items, 0..) |piece, i| {
            if (piece.len == len) {
                _ = p.spare.swapRemove(i);
                return piece.ptr;
            }
        }
        // Room in the list for it to come back to, before it is given.
        p.spare.ensureUnusedCapacity(p.from, 1) catch return null;
        const piece = p.from.alignedAlloc(u8, .fromByteUnits(BoxArena.block_align), len) catch return null;
        return piece.ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        const p: *Pieces = @ptrCast(@alignCast(ctx));
        p.spare.append(p.from, @alignCast(memory)) catch {}; // lost to the line, not leaked
    }

    fn noResize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn noRemap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
};

/// Names bound at a top level: the session's, or a module's. Every
/// closure defined in it points back at it (that is how functions call
/// each other by name), and the scope's slots hold those closures: the
/// one cycle in the value graph, and it is collected knowingly — a
/// scope nobody holds (`held`) whose closures are referenced only from
/// its own slots is garbage, checked at every reclaim (see
/// `scopeGarbage`).
pub const Scope = struct {
    /// Closures whose scope this is.
    rc: usize,
    /// The interpreter (the session) or a running `use` holds it.
    held: bool,
    heap: std.mem.Allocator,
    names: std.ArrayList([]const u8) = .empty,
    slots: std.ArrayList(Slot) = .empty,
    next: ?*Scope = null,

    const Slot = struct { value: Value, box: ?*Box };

    fn find(s: *Scope, name: []const u8) ?*Slot {
        for (s.names.items, 0..) |n, i| {
            if (nameEq(n, name)) return &s.slots.items[i];
        }
        return null;
    }
};

/// Are two names the same? Asked for every name a program reads, of
/// every name in reach, so the common answer (no: another length,
/// another first letter) is given without a call.
inline fn nameEq(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (a.ptr == b.ptr or a.len == 0) return true;
    if (a[0] != b[0]) return false;
    return std.mem.eql(u8, a[1..], b[1..]);
}

/// A function call's locals: captures, parameters, `$in`, and every
/// `let` in the body. The lists are the line's memory and are used
/// again by the next call; the values are wherever they were made.
const Frame = struct {
    names: std.ArrayList([]const u8) = .empty,
    vals: std.ArrayList(Value) = .empty,
    /// Per local: does its value hold a function or a handle? Worked
    /// out when a loop's turn first needs to know, and kept until the
    /// name is bound again.
    refs: std.ArrayList(Refs) = .empty,
    /// What this call answers is carried on by its caller (`reduce`).
    carry: bool = false,

    const Refs = enum { unknown, none, some };

    fn get(f: *Frame, name: []const u8) ?Value {
        var i = f.names.items.len;
        while (i > 0) : (i -= 1) {
            if (nameEq(f.names.items[i - 1], name)) return f.vals.items[i - 1];
        }
        return null;
    }

    /// Room for the `n` names a call begins with. A new frame is given
    /// what it asks for and a little over, and no more: the lists'
    /// own way of growing gave a frame of two names 630 bytes, and a
    /// function that calls itself and waits holds a frame a level, so
    /// that was what bounded how deep it could go in a line's memory.
    fn room(f: *Frame, a: std.mem.Allocator, n: usize) Error!void {
        if (f.names.capacity >= n) return;
        const want = @max(n + 2, 4);
        try f.names.ensureTotalCapacityPrecise(a, want);
        try f.vals.ensureTotalCapacityPrecise(a, want);
        try f.refs.ensureTotalCapacityPrecise(a, want);
    }

    /// One more name, in room already made. A name already there is
    /// hidden by it (names are looked for from the newest), which is
    /// what a parameter does to a capture of the same name.
    fn push(f: *Frame, name: []const u8, v: *const Value) void {
        f.names.appendAssumeCapacity(name);
        f.vals.appendAssumeCapacity(v.*);
        f.refs.appendAssumeCapacity(.unknown);
    }

    fn set(f: *Frame, a: std.mem.Allocator, name: []const u8, v: Value) Error!void {
        var i = f.names.items.len;
        while (i > 0) : (i -= 1) {
            if (nameEq(f.names.items[i - 1], name)) {
                f.vals.items[i - 1] = v;
                f.refs.items[i - 1] = .unknown;
                return;
            }
        }
        try f.names.ensureUnusedCapacity(a, 1);
        try f.vals.ensureUnusedCapacity(a, 1);
        try f.refs.ensureUnusedCapacity(a, 1);
        f.names.appendAssumeCapacity(name);
        f.vals.appendAssumeCapacity(v);
        f.refs.appendAssumeCapacity(.unknown);
    }
};

pub const Error = error{ OutOfMemory, Syntax, Runtime, Exit };

/// The environment: commands the language does not define itself.
/// Return null for an unknown name (the interpreter reports it).
/// `signature`, when a host has one for a name, is checked around the
/// call: arguments and input before, the answer after. `use name` asks
/// for `module name` first (a bare name is looked up in a store, a path
/// in the view) and falls back to `open`.
const int_too_big = "the answer does not fit in an int";

pub const Host = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, it: *Interp, name: []const u8, args: []const Value, input: ?Value) Error!?Value,
    signature: ?*const fn (ctx: *anyopaque, name: []const u8) ?Signature = null,
    /// Has the person at the keyboard asked for what is running to
    /// stop? Asked now and then while a loop turns and calls are made;
    /// a host with nobody to ask leaves it unset.
    interrupted: ?*const fn (ctx: *anyopaque) bool = null,
    /// More stack, for calls that nest deeper than the host's own goes;
    /// a host with none to give leaves it unset, and its own stack is
    /// then the bound.
    stack: ?StackSource = null,
};

/// Where a host finds more stack when its own runs low (see
/// `Limits.stack_floor`): memory of its own choosing, a piece at a
/// time, each taken when calls nest that deep and handed back when
/// they have returned. `take` answers `bytes` of memory or null when
/// there is none; `give` has back exactly what a `take` answered.
pub const StackSource = struct {
    ctx: *anyopaque,
    take: *const fn (ctx: *anyopaque, bytes: usize) ?[]align(16) u8,
    give: *const fn (ctx: *anyopaque, piece: []align(16) u8) void,
};

/// How far one line may go before it is taken for a mistake. They are
/// the host's to set: a shell keeps them, since a goof at a prompt
/// should come back; a script run as a program has no bound on its
/// loops, since it can be stopped and a real one will pass any number.
pub const Limits = struct {
    /// Turns of one `for` or `while`; null for no bound.
    loop_turns: ?usize = 100_000,
    /// Items one `range` may make (it builds them all, for now).
    list_items: usize = 1_000_000,
    /// How deep calls may nest, where a function waits for the answer
    /// of the one it called. Each costs the host's own stack, so the
    /// bound is the host's to set by the stack it has. A function
    /// whose last act is a call does not wait and is not counted.
    call_depth: usize = max_call_depth,
    /// The lowest address the host's stack may reach in a call, or 0
    /// for no such bound. A count of calls cannot know what each cost;
    /// this is the stack itself, with whatever the host keeps back for
    /// the commands a function may run at the bottom of it.
    stack_floor: usize = 0,
    /// How much stack, in all, calls may take from the host's
    /// `stack` source once they have passed the floor; 0 for none.
    stack_room: usize = 0,
    /// What is kept back at the bottom of each piece taken, as the
    /// floor keeps it back on the host's own stack: room for the
    /// commands a function may run there.
    stack_reserve: usize = 0,
};

/// Commands and keywords defined by the language itself.
pub const builtin_names = [_][]const u8{
    "echo",       "len",         "first",    "last",       "reverse",    "where",     "sort-by", "select",
    "sort",       "uniq",        "group-by", "take-while", "skip-while", "collect",   "get",     "merge",
    "lines",      "keys",        "let",      "def",        "fn",         "if",        "for",     "while",
    "match",      "try",         "use",      "not",        "and",        "or",        "true",    "false",
    "null",       "else",        "in",       "ok",         "err",        "map",       "filter",  "reduce",
    "any",        "all",         "find",     "range",      "join",       "split",     "str",     "int",
    "float",      "round",       "floor",    "ceil",       "type",       "shape",     "check",   "signature",
    "to-data",    "from-data",   "to-bytes", "from-bytes", "to-json",    "from-json", "each",    "eager",
    "chunk",      "to-ints",     "bits",     "from-bits",  "bit-and",    "bit-or",    "bit-xor", "bit-not",
    "shift-left", "shift-right",
};

/// The builtins' signatures: what each takes and answers, checked at
/// the call exactly as a host command's is, and what `signature NAME`
/// and an editor's hover show. `where` is not here (it takes an
/// unevaluated expression); `check` takes its shape last and says so
/// itself.
const S = struct {
    const str_or_bytes: Shape = .{ .one_of = &.{ .string, .bytes } };
    const bytes_from: Shape = .{ .one_of = &.{ .string, .bytes, ints } };
    const bit_source: Shape = .{ .one_of = &.{ .int, .bytes, ints } };
    const number_or_text: Shape = .{ .one_of = &.{ .string, .int, .float, .exact } };
    const number: Shape = .{ .one_of = &.{ .int, .float, .exact } };
    const table_or_record: Shape = .{ .one_of = &.{ .table, .record } };
    const record_or_nothing: Shape = .{ .one_of = &.{ .record, .nothing } };
    const strings: Shape = .{ .list_of = &.string };
    const ints: Shape = .{ .list_of = &.int };
    const int_result = resultShape(.int, .string);
    const float_result = resultShape(.float, .string);
    const text_result = resultShape(.string, .string);
    const fn_param = Param{ .name = "f", .shape = .function };
    const value_param = Param{ .name = "value", .optional = true };
    const text_param = Param{ .name = "text", .shape = .string, .optional = true };
    const in_any: Input = .{ .optional = .any };
    const in_list: Input = .{ .required = .list }; // a table is a list of records
};

const BuiltinSig = struct { name: []const u8, sig: Signature };

const builtin_sigs = [_]BuiltinSig{
    .{ .name = "echo", .sig = .{ .rest = .any, .input = S.in_any, .ret = .string } },
    .{ .name = "len", .sig = .{ .params = &.{S.value_param}, .input = S.in_any, .ret = .int } },
    .{ .name = "first", .sig = .{ .params = &.{.{ .name = "count", .shape = .int, .optional = true }}, .input = S.in_list, .ret = .any } },
    .{ .name = "last", .sig = .{ .params = &.{.{ .name = "count", .shape = .int, .optional = true }}, .input = S.in_list, .ret = .any } },
    .{ .name = "reverse", .sig = .{ .input = S.in_list, .ret = .list } },
    .{ .name = "sort-by", .sig = .{ .params = &.{.{ .name = "column", .shape = .string }}, .rest = .{ .word = "--desc" }, .input = .{ .required = .table }, .ret = .table } },
    .{ .name = "sort", .sig = .{ .rest = .{ .word = "--desc" }, .input = S.in_list, .ret = .list } },
    .{ .name = "uniq", .sig = .{ .input = S.in_list, .ret = .list } },
    .{ .name = "group-by", .sig = .{ .params = &.{.{ .name = "column", .shape = .string }}, .input = .{ .required = .table }, .ret = .table } },
    .{ .name = "select", .sig = .{ .params = &.{.{ .name = "column", .shape = .string }}, .rest = .string, .input = .{ .required = S.table_or_record }, .ret = S.table_or_record } },
    .{ .name = "get", .sig = .{ .params = &.{.{ .name = "field", .shape = .string }}, .input = .{ .required = .any }, .ret = .any } },
    .{ .name = "merge", .sig = .{ .params = &.{.{ .name = "changes", .shape = .record }}, .input = .{ .required = .record }, .ret = .record } },
    .{ .name = "keys", .sig = .{ .input = .{ .required = S.table_or_record }, .ret = S.strings } },
    .{ .name = "lines", .sig = .{ .params = &.{S.text_param}, .input = .{ .optional = .string }, .ret = S.strings } },
    .{ .name = "to-data", .sig = .{ .params = &.{S.value_param}, .input = S.in_any, .ret = .string } },
    .{ .name = "from-data", .sig = .{ .params = &.{S.text_param}, .input = .{ .optional = .string }, .ret = .any } },
    .{ .name = "to-json", .sig = .{ .params = &.{S.value_param}, .input = S.in_any, .ret = .string } },
    .{ .name = "from-json", .sig = .{ .params = &.{.{ .name = "text", .shape = S.str_or_bytes, .optional = true }}, .input = .{ .optional = S.str_or_bytes }, .ret = .any } },
    .{ .name = "ok", .sig = .{ .params = &.{S.value_param}, .input = S.in_any, .ret = .result } },
    .{ .name = "err", .sig = .{ .params = &.{S.value_param}, .input = S.in_any, .ret = .result } },
    .{ .name = "map", .sig = .{ .params = &.{S.fn_param}, .input = S.in_list, .ret = .list } },
    .{ .name = "filter", .sig = .{ .params = &.{S.fn_param}, .input = S.in_list, .ret = .list } },
    .{ .name = "reduce", .sig = .{ .params = &.{ .{ .name = "init" }, S.fn_param }, .input = S.in_list, .ret = .any } },
    .{ .name = "any", .sig = .{ .params = &.{S.fn_param}, .input = S.in_list, .ret = .bool } },
    .{ .name = "all", .sig = .{ .params = &.{S.fn_param}, .input = S.in_list, .ret = .bool } },
    .{ .name = "find", .sig = .{ .params = &.{S.fn_param}, .input = S.in_list, .ret = .any } },
    .{ .name = "take-while", .sig = .{ .params = &.{S.fn_param}, .input = S.in_list, .ret = .list } },
    .{ .name = "skip-while", .sig = .{ .params = &.{S.fn_param}, .input = S.in_list, .ret = .list } },
    .{ .name = "collect", .sig = .{ .input = S.in_list, .ret = .result } },
    .{ .name = "range", .sig = .{ .params = &.{ .{ .name = "from", .shape = .int }, .{ .name = "to", .shape = .int, .optional = true } }, .ret = S.ints } },
    .{ .name = "each", .sig = .{ .params = &.{S.fn_param}, .input = S.in_list, .ret = .nothing } },
    .{ .name = "eager", .sig = .{ .input = S.in_list, .ret = .list } },
    .{ .name = "join", .sig = .{ .params = &.{.{ .name = "separator", .shape = .string, .optional = true }}, .input = .{ .required = S.strings }, .ret = .string } },
    .{ .name = "split", .sig = .{ .params = &.{.{ .name = "separator", .shape = .string, .optional = true }}, .input = .{ .required = .string }, .ret = S.strings } },
    .{ .name = "str", .sig = .{ .params = &.{S.value_param}, .input = S.in_any, .ret = .string } },
    .{ .name = "int", .sig = .{ .params = &.{.{ .name = "value", .shape = S.number_or_text, .optional = true }}, .input = .{ .optional = S.number_or_text }, .ret = S.int_result } },
    .{ .name = "float", .sig = .{ .params = &.{.{ .name = "value", .shape = S.number_or_text, .optional = true }}, .input = .{ .optional = S.number_or_text }, .ret = S.float_result } },
    .{ .name = "round", .sig = .{ .params = &.{.{ .name = "value", .shape = S.number, .optional = true }}, .input = .{ .optional = S.number }, .ret = S.number } },
    .{ .name = "floor", .sig = .{ .params = &.{.{ .name = "value", .shape = S.number, .optional = true }}, .input = .{ .optional = S.number }, .ret = S.number } },
    .{ .name = "ceil", .sig = .{ .params = &.{.{ .name = "value", .shape = S.number, .optional = true }}, .input = .{ .optional = S.number }, .ret = S.number } },
    .{ .name = "type", .sig = .{ .params = &.{S.value_param}, .input = S.in_any, .ret = .string } },
    .{ .name = "check", .sig = .{ .params = &.{ .{ .name = "value" }, .{ .name = "shape", .shape = .shape, .optional = true } }, .input = S.in_any, .ret = .result } },
    .{ .name = "signature", .sig = .{ .params = &.{.{ .name = "command", .shape = .string }}, .ret = S.record_or_nothing } },
    .{ .name = "to-bytes", .sig = .{ .params = &.{.{ .name = "value", .shape = S.bytes_from, .optional = true }}, .input = .{ .optional = S.bytes_from }, .ret = .bytes } },
    .{ .name = "to-ints", .sig = .{ .params = &.{.{ .name = "bytes", .shape = .bytes, .optional = true }}, .input = .{ .optional = .bytes }, .ret = S.ints } },
    .{ .name = "bits", .sig = .{ .params = &.{.{ .name = "widths", .shape = S.ints }}, .input = .{ .required = S.bit_source }, .ret = S.ints } },
    .{ .name = "from-bits", .sig = .{ .params = &.{.{ .name = "widths", .shape = S.ints }}, .input = .{ .required = S.ints }, .ret = S.ints } },
    .{ .name = "chunk", .sig = .{ .params = &.{.{ .name = "size", .shape = .int }}, .input = S.in_list, .ret = .list } },
    .{ .name = "from-bytes", .sig = .{ .params = &.{.{ .name = "bytes", .shape = .bytes, .optional = true }}, .input = .{ .optional = .bytes }, .ret = S.text_result } },
    .{ .name = "use", .sig = .{ .params = &.{.{ .name = "module", .shape = .string }}, .ret = .record } },
};

/// A builtin's signature, or null for a name that is not one (or
/// `where`, which takes an expression).
pub fn builtinSignature(name: []const u8) ?Signature {
    return builtin_sigs[verbOf(name) orelse return null].sig;
}

/// Which of the language's own verbs a name is: its place in
/// `builtin_sigs`. A call finds this out once, the first time it is
/// made, and keeps it (`Call.verb`); found by name every time, a verb
/// called on each of a million items was mostly the looking.
fn verbOf(name: []const u8) ?u8 {
    for (builtin_sigs, 0..) |b, i| {
        if (nameEq(b.name, name)) return @intCast(i);
    }
    return null;
}

/// The same for a name written in this file, worked out when it is
/// compiled: a verb `builtin` answers to and the table does not hold
/// does not build.
inline fn vid(comptime name: []const u8) u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        for (builtin_sigs, 0..) |b, i| {
            if (std.mem.eql(u8, b.name, name)) break :blk i;
        }
        @compileError("builtin_sigs has no '" ++ name ++ "'");
    };
}

/// What a call's name is when it is no function of the program's.
const verb_unset: u8 = 0xff;
const verb_host: u8 = 0xfe;
const verb_where: u8 = 0xfd;

/// The verbs that take what is piped to them an item at a time, and
/// so are handed a list still to be made as it is.
const takes_items: [builtin_sigs.len]bool = blk: {
    const names = [_][]const u8{ "map", "filter", "take-while", "skip-while", "first", "each", "reduce", "any", "all", "find", "len", "eager", "join", "chunk", "uniq", "sort", "sort-by", "last" };
    var out = [1]bool{false} ** builtin_sigs.len;
    for (names) |n| out[vid(n)] = true;
    break :blk out;
};

/// Run `f(ctx)` with the stack beginning at `top` (the high end of a
/// piece of memory, a multiple of 16), and come back to this one. The
/// only machine code the language has: there is no other way to say
/// where the stack is. It keeps the frame register, which every
/// function it could call gives back as it found it, and finds its
/// own stack again through that.
fn onStackCode() callconv(.naked) void {
    switch (@import("builtin").cpu.arch) {
        .x86_64 => asm volatile (
            \\ push %%rbp
            \\ mov %%rsp, %%rbp
            \\ mov %%rdi, %%rsp
            \\ mov %%rdx, %%rdi
            \\ call *%%rsi
            \\ mov %%rbp, %%rsp
            \\ pop %%rbp
            \\ ret
        ),
        .aarch64 => asm volatile (
            \\ stp x29, x30, [sp, #-16]!
            \\ mov x29, sp
            \\ mov sp, x0
            \\ mov x0, x2
            \\ blr x1
            \\ mov sp, x29
            \\ ldp x29, x30, [sp], #16
            \\ ret
        ),
        else => unreachable,
    }
}
const can_hop = switch (@import("builtin").cpu.arch) {
    .x86_64, .aarch64 => true,
    else => false,
};
fn onStack(top: usize, f: *const fn (*anyopaque) callconv(.c) void, ctx: *anyopaque) void {
    const hop: *const fn (usize, *const fn (*anyopaque) callconv(.c) void, *anyopaque) callconv(.c) void = @ptrCast(&onStackCode);
    hop(top, f, ctx);
}

/// Room for `n` of something, to be written before anything reads it.
/// An allocator's own `alloc` writes over what it hands out in a build
/// that checks, which for the small things a program makes all the
/// time (a call's arguments, a record's fields) was a sixth of the work.
fn rawAlloc(a: std.mem.Allocator, comptime T: type, n: usize) Error![]T {
    if (debug_build) return a.alloc(T, n);
    if (n == 0) return &.{};
    const p = a.rawAlloc(n * @sizeOf(T), .of(T), @returnAddress()) orelse return Error.OutOfMemory;
    return @as([*]T, @ptrCast(@alignCast(p)))[0..n];
}

fn rawDupe(a: std.mem.Allocator, comptime T: type, src: []const T) Error![]T {
    const out = try rawAlloc(a, T, src.len);
    @memcpy(out, src);
    return out;
}

/// A signature as one line: `first [count?: int] (input: list) -> list`.
pub fn signatureText(a: std.mem.Allocator, name: []const u8, sig: Signature) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, name);
    if (sig.params.len > 0 or sig.rest != null) {
        try out.appendSlice(a, " [");
        for (sig.params, 0..) |p, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, p.name);
            if (p.optional) try out.append(a, '?');
            try out.appendSlice(a, ": ");
            try p.shape.write(a, &out);
        }
        if (sig.rest) |r| {
            if (sig.params.len > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, "...: ");
            try r.write(a, &out);
        }
        try out.append(a, ']');
    }
    switch (sig.input) {
        .none => {},
        .optional => |sh| {
            try out.appendSlice(a, " (input?: ");
            try sh.write(a, &out);
            try out.append(a, ')');
        },
        .required => |sh| {
            try out.appendSlice(a, " (input: ");
            try sh.write(a, &out);
            try out.append(a, ')');
        },
    }
    try out.appendSlice(a, " -> ");
    try sig.ret.write(a, &out);
    return out.items;
}

/// The line's memory in pieces, for the two stacks: handed out, taken
/// back, and JOINED. The line's allocator gives nothing back (on moss
/// it is a fixed buffer), so a piece that is done with has to be used
/// again here or not at all. Kept as they came, pieces were used again
/// only by something no larger than they were: a list that grew turn
/// by turn left every size it had been behind it, and a list of 3,000
/// items held 1.1 MB in twenty-one pieces for 150 KB of items. Free
/// pieces that lie side by side are one piece, and a larger request
/// is cut from it.
const Lumps = struct {
    from: std.mem.Allocator = undefined,
    /// Free pieces, by address, no two of them touching.
    free: std.ArrayList(Free) = .empty,
    /// Pieces handed out and not yet back.
    out: usize = 0,

    const Free = struct { addr: usize, len: usize };
    const Piece = []align(Stack.chunk_align) u8;
    comptime {
        std.debug.assert(Stack.chunk_min % grain == 0 and slab % grain == 0);
    }
    /// Pieces are whole grains, and memory is asked of the line a slab
    /// at a time, so that what comes back has neighbours to join.
    const grain = 4096;
    const slab = 64 << 10;

    fn take(l: *Lumps, need: usize) ?Piece {
        const len = sized(need);
        // Room in the list for every piece out to come back to.
        l.free.ensureTotalCapacity(l.from, l.free.items.len + l.out + 2) catch return null;
        var best: ?usize = null;
        for (l.free.items, 0..) |f, i| {
            if (f.len >= len and (best == null or f.len < l.free.items[best.?].len)) best = i;
        }
        const i = best orelse {
            const got = l.from.alignedAlloc(u8, .fromByteUnits(Stack.chunk_align), @max(len, slab)) catch
                l.from.alignedAlloc(u8, .fromByteUnits(Stack.chunk_align), len) catch return null;
            l.out += 1;
            if (got.len == len) return got;
            l.out += 1;
            l.give(@alignCast(got[len..]));
            return @alignCast(got[0..len]);
        };
        // Every size here is a whole number of grains, so what is left
        // of a piece is nothing or a piece.
        const f = &l.free.items[i];
        const addr = f.addr;
        if (f.len > len) {
            f.addr += len;
            f.len -= len;
        } else _ = l.free.orderedRemove(i);
        l.out += 1;
        return @as([*]align(Stack.chunk_align) u8, @ptrFromInt(addr))[0..len];
    }

    /// The store as an allocator that takes back what it gave: for a
    /// buffer that grows and is copied out at the end (a list being
    /// gathered), whose every earlier size would otherwise be left
    /// behind in the region it was gathered in.
    fn allocator(l: *Lumps) std.mem.Allocator {
        return .{ .ptr = l, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{ .alloc = alloc, .resize = noResize, .remap = noRemap, .free = freeBack };

    fn sized(len: usize) usize {
        return std.mem.alignForward(usize, @max(len, Stack.chunk_min), grain);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const l: *Lumps = @ptrCast(@alignCast(ctx));
        if (alignment.toByteUnits() > Stack.chunk_align) return null;
        return (l.take(len) orelse return null).ptr;
    }

    fn freeBack(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        const l: *Lumps = @ptrCast(@alignCast(ctx));
        l.give(@alignCast(memory.ptr[0..sized(memory.len)]));
    }

    fn noResize(_: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        return sized(new_len) == sized(memory.len);
    }

    fn noRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (noResize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
    }

    fn give(l: *Lumps, piece: Piece) void {
        l.out -|= 1;
        const addr = @intFromPtr(piece.ptr);
        var at: usize = 0;
        while (at < l.free.items.len and l.free.items[at].addr < addr) at += 1;
        // Joined to the one before, the one after, or both.
        if (at > 0 and l.free.items[at - 1].addr + l.free.items[at - 1].len == addr) {
            l.free.items[at - 1].len += piece.len;
            if (at < l.free.items.len and addr + piece.len == l.free.items[at].addr) {
                l.free.items[at - 1].len += l.free.items[at].len;
                _ = l.free.orderedRemove(at);
            }
            return;
        }
        if (at < l.free.items.len and addr + piece.len == l.free.items[at].addr) {
            l.free.items[at].addr = addr;
            l.free.items[at].len += piece.len;
            return;
        }
        l.free.insertAssumeCapacity(at, .{ .addr = addr, .len = piece.len });
    }
};

/// One of the interpreter's two STACKS: memory handed out by moving a
/// mark forward, and given back by moving it back. A call or a turn of
/// a loop takes its temporaries from one and returns all of them at
/// once when it ends (see `Interp.enter`). The pieces come from the
/// line's allocator and are kept for the next use; nothing is handed
/// back to it, so what a line costs is its deepest moment, not its sum.
const Stack = struct {
    /// The pieces in use, the last one filled to `off`. `n` is how
    /// many there are.
    chunks: std.ArrayList([]align(chunk_align) u8) = .empty,
    n: usize = 0,
    off: usize = 0,
    /// Where pieces come from and go back to: one store for both
    /// stacks (see `Lumps`).
    lumps: *Lumps = undefined,

    const chunk_align = 16;
    const chunk_min = 8 << 10;

    const Mark = struct { n: usize, off: usize };

    fn mark(s: *const Stack) Mark {
        return .{ .n = s.n, .off = s.off };
    }

    /// Everything handed out since `m` is given back.
    fn release(s: *Stack, m: Mark) void {
        if (debug_build) {
            // What was released reads as garbage at once: a value still
            // pointing here fails a test, not a user.
            var i = s.n;
            while (i > 0 and i >= m.n) : (i -= 1) {
                const c = s.chunks.items[i - 1];
                @memset(c[if (i == m.n) m.off else 0..if (i == s.n) s.off else c.len], 0xaa);
            }
        }
        for (s.chunks.items[m.n..]) |c| s.lumps.give(c);
        s.chunks.items.len = m.n;
        s.n = m.n;
        s.off = m.off;
    }

    /// Bytes handed out since `m`.
    fn since(s: *const Stack, m: Mark) usize {
        if (s.n == m.n) return s.off - m.off;
        var total: usize = s.off;
        var i = m.n;
        while (i + 1 < s.n) : (i += 1) total += s.chunks.items[i].len;
        if (m.n > 0) total += s.chunks.items[m.n - 1].len - m.off;
        return total;
    }

    /// Was this address handed out since `m`?
    fn young(s: *const Stack, m: Mark, addr: usize) bool {
        var i = s.n;
        while (i > 0 and i >= m.n) : (i -= 1) {
            const c = s.chunks.items[i - 1];
            const lo = @intFromPtr(c.ptr) + (if (i == m.n) m.off else 0);
            const hi = @intFromPtr(c.ptr) + (if (i == s.n) s.off else c.len);
            if (addr >= lo and addr < hi) return true;
        }
        return false;
    }

    fn allocator(s: *Stack) std.mem.Allocator {
        return .{ .ptr = s, .vtable = &vtable };
    }

    /// The piece that begins at `addr`, if one handed out whole since
    /// `m` does: taken off this stack and returned, for whoever wants
    /// what is in it without copying it.
    fn give(s: *Stack, m: Mark, addr: usize) ?[]align(chunk_align) u8 {
        var i = m.n;
        while (i < s.n) : (i += 1) {
            if (@intFromPtr(s.chunks.items[i].ptr) == addr) break;
        } else return null;
        const piece = s.chunks.orderedRemove(i);
        s.n -= 1;
        // Which piece is on top may have changed, and how full it was
        // is not kept: it counts as full.
        if (s.n > 0 and i == s.n) s.off = s.chunks.items[s.n - 1].len;
        if (s.n == 0) s.off = 0;
        return piece;
    }

    /// Put a piece back as it was before `give` (it is the top one).
    fn ungive(s: *Stack, piece: []align(chunk_align) u8) void {
        s.chunks.appendAssumeCapacity(piece);
        s.n += 1;
        s.off = piece.len;
    }

    /// Take a full piece as this stack's own, on top.
    fn take(s: *Stack, piece: []align(chunk_align) u8) error{OutOfMemory}!void {
        try s.chunks.append(s.lumps.from, piece);
        s.n += 1;
        s.off = piece.len;
    }

    const vtable = std.mem.Allocator.VTable{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const s: *Stack = @ptrCast(@alignCast(ctx));
        if (s.n > 0) {
            const c = s.chunks.items[s.n - 1];
            const at = alignment.forward(@intFromPtr(c.ptr) + s.off) - @intFromPtr(c.ptr);
            if (at + len <= c.len) {
                s.off = at + len;
                return c.ptr + at;
            }
        }
        // A piece is aligned to 16; something that wants more (a page,
        // a vector) gets room to be put where it needs to be.
        const pad = if (alignment.toByteUnits() > chunk_align) alignment.toByteUnits() else 0;
        const need = len + pad;
        s.chunks.ensureUnusedCapacity(s.lumps.from, 1) catch return null;
        const top = s.lumps.take(need) orelse return null;
        s.chunks.appendAssumeCapacity(top);
        s.n += 1;
        const at = alignment.forward(@intFromPtr(top.ptr)) - @intFromPtr(top.ptr);
        s.off = at + len;
        return top.ptr + at;
    }

    /// The last thing handed out can grow or shrink where it is.
    fn resize(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        const s: *Stack = @ptrCast(@alignCast(ctx));
        if (s.n == 0) return false;
        const c = s.chunks.items[s.n - 1];
        const start = @intFromPtr(memory.ptr) -% @intFromPtr(c.ptr);
        if (start >= c.len or start + memory.len != s.off) return new_len <= memory.len;
        if (start + new_len > c.len) return false;
        s.off = start + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        const s: *Stack = @ptrCast(@alignCast(ctx));
        if (s.n == 0) return;
        const c = s.chunks.items[s.n - 1];
        const start = @intFromPtr(memory.ptr) -% @intFromPtr(c.ptr);
        if (start < c.len and start + memory.len == s.off) s.off = start;
    }
};

/// Bindings per scope.
pub const max_vars = 128;
const max_use_depth = 8;
/// How deep calls may nest, for a host that says nothing else. A call
/// that waits for its answer costs the host's own stack: 8 to 11 KB a
/// level as measured in a release build (2026-12-09; it had been
/// written here as "about a kilobyte", was 14 to 22 KB, and the
/// evaluator's hot path was cut up to get it down), and four times
/// that in a debug one. Without a bound a function that calls itself
/// without end is a fault in the shell, not an error at its prompt. A
/// count is only safe where the stack is large; a host with a small
/// one gives the address its stack may not pass (`Limits.stack_floor`).
pub const max_call_depth = 200;

pub const Interp = struct {
    /// Where a value being made right now goes: the line's allocator
    /// at the top, and inside a call or a turn of a loop one of the two
    /// stacks, given back when that ends (see `enter`). A host command
    /// allocates its answer here.
    arena: std.mem.Allocator,
    /// The line's allocator (reset by the host between lines): what
    /// lasts for the whole evaluation, and where the stacks get their
    /// memory.
    line: std.mem.Allocator,
    stacks: [2]Stack = .{ .{}, .{} },
    lumps: Lumps = .{},
    /// Which stack `arena` is, when it is one.
    which: ?u1 = null,
    /// Calls and turns in progress.
    depth: usize = 0,
    /// Boxes ever made (a box's `born`).
    box_seq: u64 = 0,
    /// Boxes held while a call or a turn ends, and the ones being freed
    /// then.
    kept: std.ArrayList(*Box) = .empty,
    going: std.ArrayList(*Box) = .empty,
    /// The line's memory for a walk's working storage, handed back.
    pieces: Pieces = .{},
    /// The regions open now, outermost first, as far as `trail.len`.
    trail: [48]Span = undefined,
    /// The memory current now is a loop turn's own.
    in_turn: bool = false,
    /// Lists and strings that were given room to grow (see `addValues`).
    grows: [8]Grow = @splat(.{}),
    grow_next: u8 = 0,
    /// For the call about to be made: what it answers is carried on by
    /// its caller (`reduce`), and it runs in the caller's own memory.
    carry_call: bool = false,
    flat_call: bool = false,
    /// Pieces of a stack that changed hands in the copy under way.
    moved_pieces: std.ArrayList([]u8) = .empty,
    /// Boxes and scopes: must support free (a pool, a GPA, the testing
    /// allocator). An arena works too; it just never gives memory back.
    heap: std.mem.Allocator,
    host: Host,
    /// The session's scope, created on first use.
    session: ?*Scope = null,
    /// Every live scope (the session's and modules'), for the collector.
    scopes: ?*Scope = null,
    /// The scope names resolve in right now (the session's, a module's
    /// while `use` evaluates it, a closure's while it runs).
    scope: ?*Scope = null,
    /// The running function's locals, or null at a top level.
    frame: ?*Frame = null,
    /// Frames of calls that returned, kept for the next call: calls nest
    /// last-in first-out, so a line's frames cost its deepest nesting,
    /// not its number of calls (a `map` over ten thousand items reused
    /// one frame, once this existed).
    free_frames: std.ArrayList(*Frame) = .empty,
    /// Frames ever created in this line (a statistic for the tests).
    frames_made: usize = 0,
    /// Rendered output of the last evaluation.
    out: std.ArrayList(u8) = .empty,
    /// The message behind the last Syntax/Runtime error.
    err_msg: []const u8 = "",
    /// Set by `where`: the row bare words resolve against.
    row: ?Record = null,
    /// The row for the call about to be made (a `where` run later, as
    /// a step of a list still to be made).
    call_row: ?Record = null,
    /// Boxes at zero, freed when the top-level statement ends.
    dead: ?*Box = null,
    /// `?` on an err: the result unwinding to the enclosing function.
    propagating: bool = false,
    ret: Value = .nothing,
    use_depth: usize = 0,
    limits: Limits = .{},
    /// Set when the host said stop: an error no `try` catches.
    stopped: bool = false,
    polls: u32 = 0,
    /// The stack taken from the host beyond its own (see `callDeeper`):
    /// the floor of the piece calls are on now (0 on the host's own),
    /// how many pieces and how many bytes are in use, and one piece
    /// kept ready while calls are still being made.
    deep_floor: usize = 0,
    deep_pieces: u8 = 0,
    deep_bytes: usize = 0,
    deep_spare: ?[]align(16) u8 = null,
    /// What came down the pipe to the stage being evaluated: `$in`
    /// there (`5 | $in + 1`, `x | match $in { … }`). A function's own
    /// `$in` is its frame's; this is unset for the length of a call.
    stage_in: ?*const Value = null,
    call_depth: usize = 0,
    /// A function ended by calling another: what `callOnce` answered
    /// is that call (see `tailTo`), not an answer.
    tail_asked: bool = false,
    tail_had_input: bool = false,

    pub fn init(arena: std.mem.Allocator, heap: std.mem.Allocator, host: Host) Interp {
        return .{ .arena = arena, .line = arena, .heap = heap, .host = host };
    }

    /// A host-owned snapshot, independent of the evaluation arena. The host
    /// must release it; nested functions and capability handles stay alive.
    pub fn holdHostValue(self: *Interp, value: Value) Error!*Box {
        const b = try self.heap.create(Box);
        errdefer self.heap.destroy(b);
        b.* = .{ .rc = 1, .arena = BoxArena.init(self.heap), .value = .nothing, .born = self.stamp() };
        errdefer b.arena.deinit();
        b.value = try dupValue(b.arena.allocator(), value);
        retainValue(b.value);
        return b;
    }
    pub fn releaseHostValue(self: *Interp, box: *Box) void {
        self.dropBox(box);
    }
    /// A long-running nested host command (a GUI window) collects between
    /// its callbacks. Boxes that reached zero earlier in the enclosing
    /// statement — the command's own arguments among them — are owed
    /// their lifetime until that statement ends, so the command detaches
    /// them for its duration: its collections then see only what it let
    /// go itself. `restoreDead` hands them back, behind whatever the
    /// command's last release queued, for the statement's end.
    ///
    /// The command's *own* arguments are the exception: an inline closure
    /// or handle handed to it can be referenced by nothing else, so the
    /// command owns its lifetime and retires it when it finishes — a
    /// window reopened in a loop must not leave a hundred view ASTs
    /// queued for the loop's end. Boxes reachable from `own` (retained by
    /// the caller first, so they are alive) leave the pending list; their
    /// next drop to zero queues them on the command's own list.
    pub fn detachDead(self: *Interp, own: Value) ?*Box {
        var owned: [64]*Box = undefined;
        var n: usize = 0;
        collectBoxes(own, &owned, &n);
        var pending: ?*Box = null;
        var walk = self.dead;
        self.dead = null;
        while (walk) |b| {
            const next = b.next_dead;
            b.next_dead = null;
            var mine = false;
            for (owned[0..n]) |o| mine = mine or o == b;
            if (mine) {
                b.dead = false;
            } else {
                b.next_dead = pending;
                pending = b;
            }
            walk = next;
        }
        return pending;
    }
    fn collectBoxes(v: Value, out: []*Box, n: *usize) void {
        switch (v) {
            .func => |cl| if (n.* < out.len) {
                out[n.*] = cl.box;
                n.* += 1;
            },
            .handle => |h| if (n.* < out.len) {
                out[n.*] = h.box;
                n.* += 1;
            },
            .list => |l| for (l) |x| collectBoxes(x, out, n),
            .seq => |q| for (q.parts()) |x| collectBoxes(x, out, n),
            .record => |r| for (r.vals) |x| collectBoxes(x, out, n),
            else => {},
        }
    }
    /// Collect now, keeping `keep` (a value the caller has not yet bound —
    /// a host command's result on its way out) alive through it.
    pub fn reclaimKeeping(self: *Interp, keep: Value) void {
        retainValue(keep);
        self.reclaim();
        self.releaseValue(keep);
    }
    pub fn restoreDead(self: *Interp, pending: ?*Box) void {
        if (pending == null) return;
        if (self.dead == null) {
            self.dead = pending;
            return;
        }
        var last = self.dead.?;
        while (last.next_dead) |n| last = n;
        last.next_dead = pending;
    }

    /// Release everything the session holds. Nothing is leaked if every
    /// box came back: the host tests check that with the testing allocator.
    pub fn deinit(self: *Interp) void {
        if (self.session) |s| {
            self.session = null;
            self.scope = null;
            s.held = false;
        }
        self.reclaim();
        self.deepDone();
    }

    /// Parse and evaluate one program; the value of its last statement is
    /// returned AND rendered into `out` (which the caller shows and
    /// clears). Errors carry a message in err_msg. The value is good
    /// until the next call.
    pub fn run(self: *Interp, src: []const u8) Error!Value {
        self.out = .empty;
        self.stopped = false;
        self.lineReset();
        self.reclaim();
        var p = Parser{ .it = self, .lex = Lexer{ .src = src } };
        const prog = try p.top();
        var v: Value = .nothing;
        for (prog, 0..) |stmt, i| {
            if (i > 0) self.reclaim();
            v = self.evalTop(stmt) catch |e| {
                self.reclaim();
                return e;
            };
        }
        try render(v, self.arena, &self.out);
        return v;
    }

    /// Evaluate a program without touching `out` (scripts sourced from
    /// inside a command); the caller renders the value if it wants to.
    pub fn evalSource(self: *Interp, src: []const u8) Error!Value {
        var p = Parser{ .it = self, .lex = Lexer{ .src = src } };
        const prog = try p.top();
        return self.settle(try self.evalBlock(prog));
    }

    fn settleStmt(self: *Interp, stmt: *Node) Error!Value {
        var v: Value = undefined;
        try self.evalStmt(stmt, &v);
        return self.settle(v);
    }

    /// Run a script the way the prompt runs lines: every top-level
    /// statement's value is rendered into `out` as it is produced. The
    /// last statement's value is the script's (good until the next call).
    pub fn evalScript(self: *Interp, src: []const u8, out: *std.ArrayList(u8)) Error!Value {
        return self.evalScriptEach(src, out, null);
    }

    /// evalScript, telling `sink` after every statement what was just
    /// rendered (a host that shows output as it happens — a script
    /// that serves forever still says it started).
    pub fn evalScriptEach(self: *Interp, src: []const u8, out: *std.ArrayList(u8), sink: ?*const fn (text: []const u8) void) Error!Value {
        if (self.frame == null) self.lineReset();
        var p = Parser{ .it = self, .lex = Lexer{ .src = src } };
        const prog = try p.top();
        var last: Value = .nothing;
        for (prog, 0..) |stmt, i| {
            if (i > 0) self.reclaim();
            last = self.evalTop(stmt) catch |e| {
                self.reclaim();
                return e;
            };
            const before = out.items.len;
            try render(last, self.arena, out);
            if (sink) |f| f(out.items[before..]);
        }
        return last;
    }

    /// A top-level statement: an unhandled `?` is an error here.
    fn evalTop(self: *Interp, stmt: *Node) Error!Value {
        const reg = self.enter();
        const v = self.settleStmt(stmt) catch |e| {
            self.leaveFailed(reg);
            if (e == Error.Runtime and self.propagating) {
                self.propagating = false;
                var buf: std.ArrayList(u8) = .empty;
                try renderInline(self.ret, self.arena, &buf);
                return self.fail("unhandled {s}", .{buf.items});
            }
            return e;
        };
        return self.leaveWith(reg, v);
    }

    /// Parse `src` as DATA: one literal value (usually a record), nothing
    /// executable. The result lives in the arena.
    pub fn parseData(self: *Interp, src: []const u8) Error!Value {
        var p = Parser{ .it = self, .lex = Lexer{ .src = src } };
        p.setExpr(true);
        // Leading separators.
        while (p.peekAt() == .newline or p.peekAt() == .semi) _ = p.take();
        const node = try p.expr();
        while (p.peekAt() == .newline or p.peekAt() == .semi) _ = p.take();
        if (p.peekAt() != .eof) return p.syntax("data: one value expected", .{});
        return self.literal(node);
    }

    /// Reduce a literal-only tree to a value; anything else is refused.
    fn literal(self: *Interp, n: *Node) Error!Value {
        switch (n.*) {
            .lit => |v| return v,
            .word => |w| return .{ .str = w },
            .list => |items| {
                const vals = try self.arena.alloc(Value, items.len);
                for (items, 0..) |item, i| vals[i] = try self.literal(item);
                return .{ .list = vals };
            },
            .record => |fields| {
                const keys = try self.arena.alloc([]const u8, fields.len);
                const vals = try self.arena.alloc(Value, fields.len);
                for (fields, 0..) |f, i| {
                    keys[i] = f.key;
                    vals[i] = try self.literal(f.value);
                }
                return .{ .record = .{ .keys = keys, .vals = vals } };
            },
            // `{}` parses as an empty block, but data has no blocks — in a
            // data literal it is the empty record (and is how `writeData`
            // renders one, so an empty record round-trips through data,
            // e.g. across a worker channel). A non-empty block is not data.
            .block => |stmts| {
                if (stmts.len != 0) return self.fail("data: literal expected (no commands, variables, or operators)", .{});
                return .{ .record = .{ .keys = &.{}, .vals = &.{} } };
            },
            .unop => |u| {
                if (u.op == .neg) {
                    const v = try self.literal(u.operand);
                    if (v == .int) return .{ .int = -v.int };
                }
                return self.fail("data: literal expected", .{});
            },
            // An exact number, as `writeData` writes one: `(exact "1/3")`.
            // Read here, by the calculator's parser; nothing is run.
            .pipeline => |pl| if (pl.redirect == null and pl.stages.len == 1) {
                const c = switch (pl.stages[0].*) {
                    .call => |c| c,
                    else => return self.fail("data: literal expected (no commands, variables, or operators)", .{}),
                };
                if (std.mem.eql(u8, c.name, "exact") and c.args.len == 1 and c.args[0].* == .lit and c.args[0].lit == .str) {
                    var sc = self.exactScratch();
                    defer sc.deinit();
                    return self.exactValue(sc.allocator(), try self.exactOf(sc.allocator(), c.args[0].lit, "data: exact", true), "data: exact");
                }
                return self.fail("data: literal expected (no commands, variables, or operators)", .{});
            } else return self.fail("data: literal expected (no commands, variables, or operators)", .{}),
            else => return self.fail("data: literal expected (no commands, variables, or operators)", .{}),
        }
    }

    pub noinline fn fail(self: *Interp, comptime fmt: []const u8, args: anytype) Error {
        self.err_msg = std.fmt.allocPrint(self.arena, fmt, args) catch "error";
        return Error.Runtime;
    }

    // ------------------------------------------------------- memory model
    //
    // A value is never changed once made, so a newer value can point at
    // an older one and never the other way round. That is what lets a
    // call, and a turn of a loop, have memory of its own: everything
    // it makes goes on a stack, and when it ends the one thing that can
    // still be wanted — its answer, or for a turn the names it bound —
    // is copied out to whoever is waiting and the rest is given back at
    // once. Only what was made inside is copied: an answer that is an
    // old value, or holds one, still points at it.
    //
    // Two stacks, taken in turn: a call's memory is on the one its
    // caller is not using, so the answer can be copied onto the top of
    // the caller's before the call's own is let go.

    /// A call's or a turn's own memory, while it runs.
    const Region = struct { parent: std.mem.Allocator, parent_which: ?u1, stack: u1, mark: Stack.Mark, was_turn: bool = false };

    /// A region as `near` needs it: where it is, and whether the one it
    /// was entered from is the other stack (a host may have put its own
    /// allocator in between).
    const Span = struct { stack: u1, mark: Stack.Mark, parent_is_stack: bool };

    /// A list or a string with room after it. Values do not change, but
    /// one may be longer than another and start the same: `$xs + [$x]`
    /// writes into the room after `$xs` when `$xs` is the longest there
    /// is of its buffer (`used`), and answers the longer one. So adding
    /// an item a turn costs the item, not the list.
    const Grow = struct { ptr: usize = 0, cap: usize = 0, used: usize = 0, box: ?*Box = null };

    fn growOf(self: *Interp, ptr: usize) ?*Grow {
        for (&self.grows) |*g| if (g.ptr == ptr and ptr != 0) return g;
        return null;
    }

    fn growAdd(self: *Interp, ptr: usize, cap: usize, used: usize, box: ?*Box) void {
        self.grows[self.grow_next] = .{ .ptr = ptr, .cap = cap, .used = used, .box = box };
        self.grow_next = (self.grow_next + 1) % @as(u8, self.grows.len);
    }

    /// Memory is about to be given back: what grew there is forgotten.
    fn growsDropped(self: *Interp, stack: *const Stack, mark: Stack.Mark) void {
        for (&self.grows) |*g| {
            if (g.ptr != 0 and g.box == null and stack.young(mark, g.ptr)) g.ptr = 0;
        }
    }

    const Near = enum { no, current, parent };

    /// Is this address in the memory current now, or in the memory of
    /// whoever is waiting for it (a turn's loop, a call's caller)? Those
    /// are the two places something can be put from here: the waiting
    /// one is on the other stack, with nothing above it.
    fn near(self: *Interp, addr: usize) Near {
        if (self.depth == 0 or self.depth > self.trail.len) return .no;
        const here = self.trail[self.depth - 1];
        if (self.arena.ptr != @as(*anyopaque, &self.stacks[here.stack])) return .no;
        if (self.stacks[here.stack].young(here.mark, addr)) return .current;
        if (self.depth < 2 or !here.parent_is_stack) return .no;
        const par = self.trail[self.depth - 2];
        if (self.stacks[par.stack].young(par.mark, addr)) return .parent;
        return .no;
    }

    /// Can something be put in the waiting region from here?
    fn parentOpen(self: *Interp) bool {
        if (self.depth < 2 or self.depth > self.trail.len) return false;
        const here = self.trail[self.depth - 1];
        return here.parent_is_stack and self.arena.ptr == @as(*anyopaque, &self.stacks[here.stack]);
    }

    fn curYoung(self: *Interp) Young {
        const here = self.trail[self.depth - 1];
        return .{ .stack = &self.stacks[here.stack], .mark = here.mark };
    }

    /// The host reset the line's allocator: the stacks' memory and the
    /// frames went with it. Nothing to do inside an evaluation.
    fn lineReset(self: *Interp) void {
        if (self.depth != 0) return;
        self.free_frames = .empty;
        self.kept = .empty;
        self.going = .empty;
        self.moved_pieces = .empty;
        // A walk's working memory was the line's, and went with it: a
        // box that held some has nothing left to free.
        self.pieces = .{};
        for (&self.grows) |*g| {
            if (g.box == null) g.ptr = 0;
        }
        var b = self.dead;
        while (b) |box| : (b = box.next_dead) {
            if (box.scratch) box.arena.first = null;
        }
        self.stacks = .{ .{}, .{} };
        self.lumps = .{};
        self.which = null;
        self.arena = self.line;
    }

    fn stamp(self: *Interp) u64 {
        self.box_seq += 1;
        return self.box_seq;
    }

    fn enter(self: *Interp) Region {
        const w: u1 = if (self.which) |x| x ^ 1 else 0;
        self.lumps.from = self.line;
        for (&self.stacks) |*st| st.lumps = &self.lumps;
        const reg = Region{ .parent = self.arena, .parent_which = self.which, .stack = w, .mark = self.stacks[w].mark(), .was_turn = self.in_turn };
        if (self.depth < self.trail.len) {
            self.trail[self.depth] = .{ .stack = w, .mark = reg.mark, .parent_is_stack = self.which != null and self.arena.ptr == @as(*anyopaque, &self.stacks[self.which.?]) };
        }
        self.in_turn = false;
        self.arena = self.stacks[w].allocator();
        self.which = w;
        self.depth += 1;
        return reg;
    }

    fn leave(self: *Interp, reg: Region) void {
        self.growsDropped(&self.stacks[reg.stack], reg.mark);
        self.in_turn = reg.was_turn;
        self.stacks[reg.stack].release(reg.mark);
        self.arena = reg.parent;
        self.which = reg.parent_which;
        self.depth -= 1;
    }

    /// A round of a host command's own loop. A command that does the
    /// same work many times in one call (a server, a request at a
    /// time) lives for as long as a statement does, and what it makes
    /// with `it.arena` would pile up for that long. Between `round`
    /// and `roundEnd` it has memory of its own, given back at the end
    /// with the boxes made in it that nothing holds. Nothing made in a
    /// round may be kept past it.
    pub const Round = struct { reg: Region, born: u64 };

    pub fn round(self: *Interp) Round {
        return .{ .born = self.box_seq, .reg = self.enter() };
    }

    pub fn roundEnd(self: *Interp, r: Round) void {
        _ = self.leaveKeeping(r.reg, .nothing, r.born) catch {};
    }

    /// The round ended in an error on its way out: its message is kept.
    pub fn roundFailed(self: *Interp, r: Round) void {
        self.leaveFailed(r.reg);
    }

    /// Leave with an answer: it is copied out first.
    fn leaveWith(self: *Interp, reg: Region, v: Value) Error!Value {
        var out = v;
        try self.leaveWithAt(reg, &out);
        return out;
    }

    /// The same, with the answer where it is. One that is all in
    /// itself (a number, a truth) or is held elsewhere (a function)
    /// has nothing to copy.
    fn leaveWithAt(self: *Interp, reg: Region, v: *Value) Error!void {
        switch (v.*) {
            .nothing, .bool, .int, .float, .func, .handle => {},
            else => try self.liftAt(reg, v),
        }
        self.leave(reg);
    }

    noinline fn liftAt(self: *Interp, reg: Region, v: *Value) Error!void {
        self.moved_pieces.items.len = 0;
        const y = self.youngOf(reg);
        self.liftIn(reg.parent, &y, v) catch |e| {
            self.leaveFailed(reg);
            return e;
        };
    }

    /// What `reg` made, and where it goes when it is copied out.
    fn youngOf(self: *Interp, reg: Region) Young {
        var y = Young{ .stack = &self.stacks[reg.stack], .mark = reg.mark };
        const other = &self.stacks[reg.stack ^ 1];
        if (reg.parent.ptr == @as(*anyopaque, other)) {
            y.to = .{ .stack = other };
        } else if (reg.parent.ptr == self.line.ptr and reg.parent.vtable == self.line.vtable) {
            y.to = .line;
        }
        return y;
    }

    /// Leave on the way out of an error: what the error carries (its
    /// message, the `err` a `?` is returning) is what is copied out.
    fn leaveFailed(self: *Interp, reg: Region) void {
        self.moved_pieces.clearRetainingCapacity();
        const y = Young{ .stack = &self.stacks[reg.stack], .mark = reg.mark };
        if (y.has(@intFromPtr(self.err_msg.ptr), self.err_msg.len)) {
            self.err_msg = reg.parent.dupe(u8, self.err_msg) catch "out of memory";
        }
        if (self.propagating) {
            self.ret = self.lift(reg.parent, y, self.ret) catch blk: {
                self.propagating = false;
                self.err_msg = "out of memory";
                break :blk .nothing;
            };
        } else self.ret = .nothing;
        self.leave(reg);
    }

    /// What a region made: the addresses `lift` copies.
    const Young = struct {
        stack: *Stack,
        mark: Stack.Mark,
        /// Where a large part may be moved whole and not copied: the
        /// stack the copy is going to, or the line's own memory.
        to: To = .copy,
        /// Boxes about to be freed: what points into them is copied
        /// out as what points into the region is.
        going: []const *Box = &.{},

        const To = union(enum) { copy, line, stack: *Stack };

        fn has(y: *const Young, addr: usize, len: usize) bool {
            if (len == 0) return false;
            if (y.stack.young(y.mark, addr)) return true;
            for (y.going) |b| if (!b.scratch and b.arena.has(addr)) return true;
            return false;
        }
    };

    /// A string or a list big enough to begin a piece of a stack
    /// changes hands with the piece and is not copied: a page read
    /// into memory and returned through three calls was copied three
    /// times, and needed twice its size each time. The piece is
    /// remembered: whatever else is in it has moved too, and is still
    /// to be looked into (see `inMoved`).
    fn moved(self: *Interp, y: *const Young, addr: usize, bytes: usize) bool {
        if (y.to == .copy or bytes < move_min) return false;
        self.moved_pieces.ensureUnusedCapacity(self.line, 1) catch return false;
        const piece = y.stack.give(y.mark, addr) orelse return false;
        switch (y.to) {
            .copy => unreachable,
            .line => {},
            .stack => |dst| dst.take(piece) catch {
                y.stack.ungive(piece);
                return false;
            },
        }
        self.moved_pieces.appendAssumeCapacity(piece);
        return true;
    }
    const move_min = 4 << 10;

    /// Is this in a piece that changed hands during this copy? Such a
    /// part stays where it is, and what it points at is brought out
    /// and written into it.
    fn inMoved(self: *Interp, addr: usize, len: usize) bool {
        if (len == 0) return false;
        for (self.moved_pieces.items) |p| {
            if (addr >= @intFromPtr(p.ptr) and addr < @intFromPtr(p.ptr) + p.len) return true;
        }
        return false;
    }

    /// `v` with every part of it that is in `y` copied into `a`; the
    /// parts made before are shared, not copied, and not looked into
    /// (nothing old points at anything new).
    fn lift(self: *Interp, a: std.mem.Allocator, y: Young, v: Value) Error!Value {
        var out = v;
        try self.liftIn(a, &y, &out);
        return out;
    }

    /// The same, for a value where it is: what it holds that is young
    /// is copied, and the value is made to name the copies. A value
    /// passed about whole to be answered whole was copied at every
    /// step, as answers were (see `evalNode`).
    noinline fn liftIn(self: *Interp, a: std.mem.Allocator, y: *const Young, v: *Value) Error!void {
        switch (v.*) {
            .nothing, .bool, .int, .float => {},
            .func, .handle => {},
            .str => |*t| {
                if (y.has(@intFromPtr(t.ptr), t.len) and !self.moved(y, @intFromPtr(t.ptr), t.len)) t.* = try self.liftBytes(a, t.*);
            },
            .bytes, .exact => |*t| {
                if (y.has(@intFromPtr(t.ptr), t.len) and !self.moved(y, @intFromPtr(t.ptr), t.len)) t.* = try self.liftBytes(a, t.*);
            },
            .list => |*l| l.* = try self.liftVals(a, y, l.*),
            .record => |*r| {
                r.keys = try self.liftStrs(a, y, r.keys);
                r.vals = try self.liftVals(a, y, r.vals);
            },
            .table => |*t| {
                t.cols = try self.liftStrs(a, y, t.cols);
                if (!y.has(@intFromPtr(t.rows.ptr), t.rows.len)) {
                    if (self.inMoved(@intFromPtr(t.rows.ptr), t.rows.len)) {
                        for (@constCast(t.rows)) |*r| r.* = try self.liftVals(a, y, r.*);
                    }
                    return;
                }
                const rows = try a.alloc([]const Value, t.rows.len);
                for (t.rows, 0..) |r, i| rows[i] = try self.liftVals(a, y, r);
                t.rows = rows;
            },
            .result => |*rp| {
                const r = rp.*;
                if (!y.has(@intFromPtr(r), 1)) {
                    if (self.inMoved(@intFromPtr(r), 1)) try self.liftIn(a, y, &@constCast(r).val);
                    return;
                }
                const out = try a.create(Result);
                out.* = .{ .ok = r.ok, .val = r.val };
                try self.liftIn(a, y, &out.val);
                rp.* = out;
            },
            .shape => |*sh| {
                if (y.has(@intFromPtr(sh.*), 1) or self.inMoved(@intFromPtr(sh.*), 1)) sh.* = try dupShapePtr(a, sh.*);
            },
            .seq => |*qp| {
                const q = qp.*;
                if (!y.has(@intFromPtr(q), 1) and !self.inMoved(@intFromPtr(q), 1)) return;
                const out = try a.create(Seq);
                const ps = q.parts();
                var p0 = ps[0];
                var p1 = ps[1];
                try self.liftIn(a, y, &p0);
                try self.liftIn(a, y, &p1);
                out.* = q.with(p0, p1);
                qp.* = out;
            },
        }
    }

    fn liftVals(self: *Interp, a: std.mem.Allocator, y: *const Young, vs: []const Value) Error![]const Value {
        if (!y.has(@intFromPtr(vs.ptr), vs.len)) {
            if (self.inMoved(@intFromPtr(vs.ptr), vs.len)) {
                for (@constCast(vs)) |*x| try self.liftIn(a, y, x);
            }
            return vs;
        }
        if (self.moved(y, @intFromPtr(vs.ptr), vs.len * @sizeOf(Value))) {
            // The list went whole; what its items point at is still to
            // be brought out, and is written where the items are.
            for (@constCast(vs)) |*x| try self.liftIn(a, y, x);
            return vs;
        }
        // A list that had room to grow keeps it where it goes: copied
        // to its exact length it would be made anew at the next item
        // added, and a loop squeezing out what it had replaced would
        // then copy the whole list every turn.
        var room: usize = vs.len;
        const grow = self.growOf(@intFromPtr(vs.ptr));
        if (grow) |g| {
            if (g.box == null and g.used == vs.len) room = @max(g.cap, vs.len) else g.ptr = 0;
        }
        const out = try rawAlloc(a, Value, room);
        for (vs, out[0..vs.len]) |*x, *o| {
            o.* = x.*;
            switch (x.*) {
                .nothing, .bool, .int, .float, .func, .handle => {},
                else => try self.liftIn(a, y, o),
            }
        }
        if (grow) |g| {
            if (g.ptr != 0) g.* = .{ .ptr = @intFromPtr(out.ptr), .cap = room, .used = vs.len };
        }
        return out[0..vs.len];
    }

    /// Text or bytes copied out, with its room to grow if it had some.
    fn liftBytes(self: *Interp, a: std.mem.Allocator, t: []const u8) Error![]const u8 {
        const g = self.growOf(@intFromPtr(t.ptr)) orelse return rawDupe(a, u8, t);
        if (g.box != null or g.used != t.len) {
            g.ptr = 0;
            return rawDupe(a, u8, t);
        }
        const out = try rawAlloc(a, u8, @max(g.cap, t.len));
        @memcpy(out[0..t.len], t);
        g.* = .{ .ptr = @intFromPtr(out.ptr), .cap = out.len, .used = t.len };
        return out[0..t.len];
    }

    fn liftStrs(self: *Interp, a: std.mem.Allocator, y: *const Young, ss: []const []const u8) Error![]const []const u8 {
        if (!y.has(@intFromPtr(ss.ptr), ss.len)) {
            if (self.inMoved(@intFromPtr(ss.ptr), ss.len)) {
                for (@constCast(ss)) |*t| {
                    if (y.has(@intFromPtr(t.ptr), t.len)) t.* = try a.dupe(u8, t.*);
                }
            }
            return ss;
        }
        const out = try rawAlloc(a, []const u8, ss.len);
        for (ss, 0..) |t, i| out[i] = if (y.has(@intFromPtr(t.ptr), t.len)) try rawDupe(a, u8, t) else t;
        return out;
    }

    /// What a stack holds since `mark` is squeezed down to what `roots`
    /// still reach. A loop that binds a name again every turn leaves
    /// the old value behind each time; this is what takes them away,
    /// and it is called when they have come to outweigh what is kept,
    /// so its cost is a share of the work that made them.
    noinline fn compact(self: *Interp, w: u1, mark: Stack.Mark, roots: []Value) Error!void {
        self.moved_pieces.clearRetainingCapacity();
        const home = &self.stacks[w];
        const other = &self.stacks[w ^ 1];
        const om = other.mark();
        const saved = other.allocator().dupe(Value, roots) catch return;
        const y = Young{ .stack = home, .mark = mark };
        for (roots) |*r| {
            r.* = self.lift(other.allocator(), y, r.*) catch {
                // No room to do it: nothing has moved yet.
                @memcpy(roots, saved);
                self.growsDropped(other, om);
                other.release(om);
                return;
            };
        }
        self.growsDropped(home, mark);
        home.release(mark);
        const back = Young{ .stack = other, .mark = om };
        for (roots) |*r| r.* = try self.lift(home.allocator(), back, r.*);
        self.growsDropped(other, om);
        other.release(om);
    }

    fn holdBox(self: *Interp, b: *Box) Error!void {
        try self.kept.append(self.line, b);
        b.rc += 1;
    }

    fn unkeep(self: *Interp, from: usize) void {
        while (self.kept.items.len > from) self.dropBox(self.kept.pop().?);
    }

    /// Take off the dead list the boxes made since `born` that nothing
    /// holds: the ones that will be freed once what outlives them has
    /// been copied out of them. An older box stays, for the
    /// statement's end: something older may be reading it. Answers
    /// where in `going` they start.
    fn pickDead(self: *Interp, born: u64) usize {
        const from = self.going.items.len;
        var link = &self.dead;
        while (link.*) |b| {
            if (b.rc == 0 and b.born > born) {
                self.going.append(self.line, b) catch break;
                link.* = b.next_dead;
                b.next_dead = null;
            } else link = &b.next_dead;
        }
        return from;
    }

    /// Free what `pickDead` took. What these held and now nothing does
    /// (a function one of them had captured) joins the dead list, for
    /// whoever ends next.
    fn freePicked(self: *Interp, from: usize) void {
        while (self.going.items.len > from) {
            const b = self.going.pop().?;
            b.dead = false;
            self.freeBox(b);
        }
    }

    /// Put them back: there was no room to copy out of them.
    fn unpick(self: *Interp, from: usize) void {
        while (self.going.items.len > from) {
            const b = self.going.pop().?;
            b.next_dead = self.dead;
            self.dead = b;
        }
    }

    /// Is there a box made since `born` that nothing holds?
    fn anyDead(self: *Interp, born: u64) bool {
        var walk = self.dead;
        while (walk) |b| : (walk = b.next_dead) {
            if (b.rc == 0 and b.born > born) return true;
        }
        return false;
    }

    /// The functions and handles a value holds, each held once more.
    fn keepRefs(self: *Interp, v: Value) Error!void {
        switch (v) {
            .func => |cl| try self.holdBox(cl.box),
            .handle => |h| try self.holdBox(h.box),
            .list => |l| for (l) |x| try self.keepRefs(x),
            .record => |r| for (r.vals) |x| try self.keepRefs(x),
            .table => |t| for (t.rows) |row| {
                for (row) |x| try self.keepRefs(x);
            },
            .result => |r| try self.keepRefs(r.val),
            .seq => |q| for (q.parts()) |x| try self.keepRefs(x),
            else => {},
        }
    }

    /// A loop in progress: what it needs to clean up after each turn.
    const Loop = struct { born: u64, home: ?u1, mark: Stack.Mark = .{ .n = 0, .off = 0 }, limit: usize = compact_slack };
    const compact_slack = 32 << 10;

    fn loopBegin(self: *Interp) Loop {
        var lp = Loop{ .born = self.box_seq, .home = self.which };
        if (lp.home) |w| lp.mark = self.stacks[w].mark();
        return lp;
    }

    /// A turn ended. The locals it bound are copied out to where the
    /// loop began, its memory is given back, the boxes it made and
    /// left are freed, and when the values it has replaced have piled
    /// up they are squeezed out.
    noinline fn turnEnd(self: *Interp, lp: *Loop, reg: Region) Error!void {
        // The boxes the turn made and left go with it, once the locals
        // have been held and what they point at inside those boxes
        // copied out.
        const from = self.kept.items.len;
        defer self.unkeep(from);
        var picked = self.going.items.len;
        if (self.anyDead(lp.born)) {
            const held = if (self.frame) |f| self.keepLocals(f) else true;
            if (held) picked = self.pickDead(lp.born);
        }
        if (self.frame) |f| {
            self.moved_pieces.clearRetainingCapacity();
            var y = self.youngOf(reg);
            y.going = self.going.items[picked..];
            for (f.vals.items) |*v| {
                v.* = self.lift(reg.parent, y, v.*) catch |e| {
                    self.unpick(picked);
                    self.leaveFailed(reg);
                    return e;
                };
            }
        }
        self.leave(reg);
        self.freePicked(picked);
        const f = self.frame orelse return;
        const w = lp.home orelse return;
        if (self.stacks[w].since(lp.mark) <= lp.limit) return;
        try self.compact(w, lp.mark, f.vals.items);
        lp.limit = 2 * self.stacks[w].since(lp.mark) + compact_slack;
    }

    /// Hold every function and handle the frame's locals name. False
    /// when there was no room to: the caller then frees nothing.
    fn keepLocals(self: *Interp, f: *Frame) bool {
        for (f.vals.items, f.refs.items) |v, *state| {
            if (state.* == .none) continue;
            const before = self.kept.items.len;
            self.keepRefs(v) catch return false;
            state.* = if (self.kept.items.len > before) .some else .none;
        }
        return true;
    }

    fn cur(self: *Interp) Error!*Scope {
        if (self.scope) |s| return s;
        const s = try self.newScope();
        self.session = s;
        self.scope = s;
        return s;
    }

    fn newScope(self: *Interp) Error!*Scope {
        const s = try self.heap.create(Scope);
        s.* = .{ .rc = 0, .held = true, .heap = self.heap, .next = self.scopes };
        self.scopes = s;
        return s;
    }

    /// A closure of this scope died.
    fn dropScope(self: *Interp, s: *Scope) void {
        _ = self;
        s.rc -= 1;
    }

    /// Is an unheld scope unreachable from outside itself? True when
    /// every closure that points at it is referenced exactly as many
    /// times as its own slots reference it — nothing else can name it.
    /// A closure's captures are references too, and they are counted
    /// with the slots': `let b = (adder $inc)` leaves `inc` held twice,
    /// once by its name and once by what `b` remembers, and a function
    /// made only to be remembered (`adder (fn [x] { … })`) is held by
    /// nothing else. Counting slots alone, a session that had ever
    /// composed two functions was never garbage (2026-12-08: found by
    /// the leak check, on the documentation's own example).
    fn scopeGarbage(self: *Interp, s: *Scope) bool {
        const Seen = struct { box: *Box, k: usize };
        var seen: std.ArrayList(Seen) = .empty;
        defer seen.deinit(self.heap);
        for (s.slots.items) |slot| {
            countClosures(s, slot.value, &seen, self.heap) catch return false;
        }
        if (seen.items.len != s.rc) return false;
        for (seen.items) |e| {
            if (e.box.rc != e.k) return false;
        }
        return true;
    }

    fn countClosures(s: *Scope, v: Value, seen: anytype, heap: std.mem.Allocator) Error!void {
        switch (v) {
            .func => |cl| {
                if (cl.scope != s) return;
                for (seen.items) |*e| {
                    if (e.box == cl.box) {
                        e.k += 1;
                        return;
                    }
                }
                try seen.append(heap, .{ .box = cl.box, .k = 1 });
                // Once per closure, however many name it: its captures
                // live exactly as long as its box does. They are
                // snapshots, so this walk ends.
                for (cl.captures) |c| try countClosures(s, c.value, seen, heap);
            },
            .list => |l| for (l) |x| try countClosures(s, x, seen, heap),
            .record => |r| for (r.vals) |x| try countClosures(s, x, seen, heap),
            .table => |t| for (t.rows) |row| {
                for (row) |x| try countClosures(s, x, seen, heap);
            },
            .result => |r| try countClosures(s, r.val, seen, heap),
            .seq => |q| for (q.parts()) |x| try countClosures(s, x, seen, heap),
            else => {},
        }
    }

    /// Tear a garbage scope down: its slots drop their boxes, the
    /// closures among them die (each taking one reference off the
    /// scope), and the scope itself goes once the count is zero.
    fn freeScope(self: *Interp, s: *Scope) void {
        var link = &self.scopes;
        while (link.*) |sc| : (link = &sc.next) {
            if (sc == s) {
                link.* = sc.next;
                break;
            }
        }
        for (s.slots.items) |slot| {
            if (slot.box) |b| self.dropBox(b);
        }
        for (s.names.items) |n| self.heap.free(n);
        s.names.deinit(self.heap);
        s.slots.deinit(self.heap);
        self.drainDead();
        std.debug.assert(s.rc == 0);
        self.heap.destroy(s);
    }

    /// Put a value in a box of its own: a deep copy, functions inside
    /// retained. A function's value IS its box: retained, not copied.
    fn boxValue(self: *Interp, v: Value) Error!*Box {
        if (v == .func) {
            v.func.box.rc += 1;
            return v.func.box;
        }
        if (v == .handle) {
            v.handle.box.rc += 1;
            return v.handle.box;
        }
        const b = try self.heap.create(Box);
        b.* = .{ .rc = 1, .arena = BoxArena.init(self.heap), .value = .nothing, .born = self.stamp() };
        b.value = try self.dupRetained(b.arena.allocator(), v);
        return b;
    }

    /// Deep copy for escaping values: like dupValue, plus a reference on
    /// every function inside.
    fn dupRetained(self: *Interp, a: std.mem.Allocator, v: Value) Error!Value {
        _ = self;
        retainValue(v);
        return dupValue(a, v);
    }

    fn dropBox(self: *Interp, b: *Box) void {
        b.rc -= 1;
        if (b.rc > 0 or b.dead) return;
        b.dead = true;
        b.next_dead = self.dead;
        self.dead = b;
    }

    /// Free the boxes that reached zero during the statement that just
    /// ended. A box retained again meanwhile (a module's bindings, read
    /// into a record after their scope died) is simply kept.
    pub fn reclaim(self: *Interp) void {
        while (true) {
            self.drainDead();
            var freed = false;
            var it = self.scopes;
            while (it) |s| {
                const next = s.next;
                if (!s.held and self.scopeGarbage(s)) {
                    self.freeScope(s);
                    freed = true;
                }
                it = next;
            }
            if (!freed) break;
        }
    }

    fn drainDead(self: *Interp) void {
        while (self.dead) |b| {
            self.dead = b.next_dead;
            b.dead = false;
            b.next_dead = null;
            if (b.rc > 0) continue;
            self.freeBox(b);
        }
    }

    fn freeBox(self: *Interp, b: *Box) void {
        for (&self.grows) |*g| {
            if (g.box == b) g.* = .{};
        }
        if (b.value == .func) {
            const cl = b.value.func;
            for (cl.captures) |c| self.releaseValue(c.value);
            self.dropScope(cl.scope);
        } else if (b.value == .handle) {
            const h = b.value.handle;
            if (!h.closed) h.drop(h.ctx, h.kind, h.id);
        } else self.releaseValue(b.value);
        // In a test build a freed function or handle reads as garbage
        // at once (the testing allocator would let a stale one work).
        if (debug_build) switch (b.value) {
            .func => |cl| @constCast(cl).* = undefined,
            .handle => |h| @constCast(h).* = undefined,
            else => {},
        };
        b.arena.deinit();
        self.heap.destroy(b);
    }

    /// Drop the references a value holds (the functions inside it).
    fn releaseValue(self: *Interp, v: Value) void {
        switch (v) {
            .func => |cl| self.dropBox(cl.box),
            .handle => |h| self.dropBox(h.box),
            .list => |l| for (l) |x| self.releaseValue(x),
            .record => |r| for (r.vals) |x| self.releaseValue(x),
            .table => |t| for (t.rows) |row| {
                for (row) |x| self.releaseValue(x);
            },
            .result => |r| self.releaseValue(r.val),
            .seq => |q| for (q.parts()) |x| self.releaseValue(x),
            else => {},
        }
    }

    // ---------------------------------------------------------- variables

    pub fn lookup(self: *Interp, name: []const u8) ?Value {
        return if (self.lookupPtr(name)) |p| p.* else null;
    }

    /// Where a name's value is, to be read at once: the next thing
    /// bound may move it.
    fn lookupPtr(self: *Interp, name: []const u8) ?*const Value {
        if (self.stage_in) |v| {
            if (name.len == 2 and name[0] == 'i' and name[1] == 'n') return v;
        }
        if (self.frame) |f| {
            var i = f.names.items.len;
            while (i > 0) : (i -= 1) {
                if (nameEq(f.names.items[i - 1], name)) return &f.vals.items[i - 1];
            }
        }
        if (self.scope) |s| {
            if (s.find(name)) |slot| return &slot.value;
        }
        return null;
    }

    /// Bind in the running function's frame, or at the top level.
    fn bind(self: *Interp, name: []const u8, v: Value) Error!void {
        if (self.frame) |f| return f.set(self.line, name, v);
        const box: ?*Box = if (v.isScalar()) null else try self.boxValue(v);
        try self.bindSlot(name, if (box) |b| b.value else v, box);
    }

    pub const SessionName = struct { name: []const u8, function: bool };

    /// What the session has bound, at most `out.len` of them: each name,
    /// and whether its value is a function (called by its name) or not
    /// (read as `$name`). For a shell's completion; the names are the
    /// session's and are read at once (the next binding may move them).
    pub fn sessionNames(self: *Interp, out: []SessionName) []SessionName {
        const s = self.session orelse return out[0..0];
        const n = @min(out.len, s.names.items.len);
        for (out[0..n], s.names.items[0..n], s.slots.items[0..n]) |*o, name, slot| o.* = .{ .name = name, .function = slot.value == .func };
        return out[0..n];
    }

    /// Bind in the session (the host's way to preset a variable).
    pub fn setVar(self: *Interp, name: []const u8, v: Value) Error!void {
        const saved = self.frame;
        self.frame = null;
        defer self.frame = saved;
        try self.bind(name, v);
    }

    /// Install a slot value (already boxed, or a scalar) under a name in
    /// the current scope, dropping what the name held before.
    fn bindSlot(self: *Interp, name: []const u8, v: Value, box: ?*Box) Error!void {
        const s = try self.cur();
        if (s.find(name)) |slot| {
            const old = slot.box;
            slot.* = .{ .value = v, .box = box };
            if (old) |b| self.dropBox(b);
            return;
        }
        if (s.names.items.len == max_vars) return self.fail("too many variables", .{});
        const n = try self.heap.dupe(u8, name);
        errdefer self.heap.free(n);
        try s.names.append(self.heap, n);
        s.slots.append(self.heap, .{ .value = v, .box = box }) catch |e| {
            _ = s.names.pop();
            return e;
        };
    }

    // --------------------------------------------------------- evaluation

    fn evalBlock(self: *Interp, stmts: []const *Node) Error!Value {
        var v: Value = undefined;
        try self.blockInto(stmts, &v);
        return v;
    }

    noinline fn blockInto(self: *Interp, stmts: []const *Node, out: *Value) Error!void {
        // A statement that is not the last is there for what it does:
        // a list it leaves still to be made is made, and dropped.
        out.* = .nothing;
        for (stmts, 0..) |s, i| {
            try self.evalStmt(s, out);
            if (i + 1 < stmts.len and (out.* == .seq or out.* == .result)) try self.settleAt(out);
        }
    }

    /// Room for `n` values, to be written before anything reads them.
    /// The allocator's own `alloc` writes over what it hands out in a
    /// build that checks, which for a call's one or two arguments was
    /// a sixth of what the call cost.
    fn valuesRaw(self: *Interp, n: usize) Error![]Value {
        return rawAlloc(self.arena, Value, n);
    }

    /// `settle`, where the value is.
    noinline fn settleAt(self: *Interp, out: *Value) Error!void {
        const v = out.*;
        out.* = try self.settle(v);
    }

    /// A node's value with any list in it made, written to `out`.
    inline fn madeInto(self: *Interp, n: *Node, out: *Value) Error!void {
        try self.evalInto(n, out);
        if (out.* == .seq or out.* == .result) try self.settleAt(out);
    }

    fn condition(self: *Interp, v: Value, what: []const u8) Error!bool {
        return switch (v) {
            .bool => |b| b,
            else => self.fail("{s}: condition is a {s}, not a bool", .{ what, v.typeName() }),
        };
    }

    fn evalStmt(self: *Interp, n: *Node, out: *Value) Error!void {
        switch (n.*) {
            .let, .def, .for_, .while_ => {
                out.* = .nothing;
                return self.evalStmtRest(n);
            },
            else => return self.evalInto(n, out),
        }
    }

    /// The statements that are there for what they do, and answer
    /// nothing.
    noinline fn evalStmtRest(self: *Interp, n: *Node) Error!void {
        switch (n.*) {
            .let => |*l| {
                // `let x = $y` at a top level shares y's box.
                if (self.frame == null and l.expr.* == .var_ and l.shape == null) {
                    if (self.scope) |s| if (s.find(l.expr.var_)) |src| if (src.box) |b| {
                        b.rc += 1;
                        try self.bindSlot(l.name, src.value, b);
                        return;
                    };
                }
                // `let x = $x + …`: the name grows by what is added, and
                // is not made again.
                const grows_self = l.shape == null and l.expr.* == .binop and l.expr.binop.op == .add and
                    l.expr.binop.lhs.* == .var_ and std.mem.eql(u8, l.expr.binop.lhs.var_, l.name);
                if (grows_self and self.frame == null) {
                    if (self.scope) |sc| if (sc.find(l.name)) |slot| if (slot.box != null) {
                        const r = try self.made(l.expr.binop.rhs);
                        if (try self.boxAppend(l.name, slot, r)) return;
                        // Not something that grows: the usual way, with
                        // what was added already worked out.
                        const whole = try self.addValues(slot.value, r, false);
                        try self.bind(l.name, whole);
                        return;
                    };
                }
                // A name holds a list that has been made: its work is
                // done once, here, however often the name is read.
                var v: Value = undefined;
                if (grows_self and self.frame != null and self.in_turn)
                    try self.evalBinopC(&l.expr.binop, true, &v)
                else
                    try self.madeInto(l.expr, &v);
                if (l.shape) |s| {
                    if (try self.mismatch(v, s, l.name)) |why| return self.fail("let: {s}", .{why});
                }
                try self.bind(l.name, v);
                return;
            },
            .def => |d| {
                try self.bind(d.name, try self.makeClosure(d.name, d.params, d.param_shapes, d.ret, d.body, false, d.src));
                return;
            },
            .for_ => |f| {
                const iter = try self.evalNode(f.iter);
                if (iter == .seq) return self.forEach(f.name, f.body, iter);
                const items: []const Value = switch (iter) {
                    .list => |l| l,
                    .table => |t| blk: {
                        const rs = try self.arena.alloc(Value, t.rows.len);
                        for (rs, 0..) |*r, i| r.* = .{ .record = t.row(i) };
                        break :blk rs;
                    },
                    .str => |s| blk: {
                        var lines: std.ArrayList(Value) = .empty;
                        var itl = std.mem.splitScalar(u8, s, '\n');
                        while (itl.next()) |line| try lines.append(self.arena, .{ .str = line });
                        break :blk lines.items;
                    },
                    else => return self.fail("for: cannot iterate a {s}", .{iter.typeName()}),
                };
                // A loop is for what it does and has no value: it had its
                // last turn's, which a prompt then showed.
                var lp = self.loopBegin();
                if (self.frame) |fr| {
                    for (items, 0..) |item, turns| {
                        try self.turn("for", turns);
                        try fr.set(self.line, f.name, item);
                        const reg = self.enter();
                        self.in_turn = true;
                        self.bodyTurn(f.body) catch |e| {
                            self.leaveFailed(reg);
                            return e;
                        };
                        try self.turnEnd(&lp, reg);
                    }
                    return;
                }
                // Top level: the loop variable is bound unboxed while the
                // loop runs (no copy per row), and boxed once at the end —
                // or on the way out of an error, so the slot never keeps
                // an arena pointer past the line.
                var current: Value = .nothing;
                errdefer self.bind(f.name, .nothing) catch {};
                for (items, 0..) |item, turns| {
                    try self.turn("for", turns);
                    current = item;
                    try self.bindSlot(f.name, item, null);
                    const reg = self.enter();
                    self.in_turn = true;
                    self.bodyTurn(f.body) catch |e| {
                        self.leaveFailed(reg);
                        return e;
                    };
                    try self.turnEnd(&lp, reg);
                }
                try self.bind(f.name, current);
                return;
            },
            .while_ => |w| {
                // The condition is part of the turn: what it makes is
                // given back with the rest.
                var lp = self.loopBegin();
                var guard: usize = 0;
                while (true) : (guard += 1) {
                    const reg = self.enter();
                    const go = self.whileTurn(w.cond, w.body, guard) catch |e| {
                        self.leaveFailed(reg);
                        return e;
                    };
                    if (!go) {
                        self.leave(reg);
                        return;
                    }
                    try self.turnEnd(&lp, reg);
                }
            },
            else => unreachable,
        }
    }

    /// `for` over a list still to be made: an item is asked for at the
    /// top of each turn and is the turn's own, so a source of any size
    /// is walked in the memory one turn takes.
    /// A loop's body, for what it does.
    fn bodyTurn(self: *Interp, body: *Node) Error!void {
        var v: Value = undefined;
        return self.madeInto(body, &v);
    }

    noinline fn forEach(self: *Interp, name: []const u8, body: *Node, source: Value) Error!void {
        // Where the walk has got to is made before the loop's mark: what
        // is squeezed out after a turn is only what came after it.
        const iter = try self.iterOf(source, "for");
        var lp = self.loopBegin();
        var turns: usize = 0;
        while (true) : (turns += 1) {
            const reg = self.enter();
            const go = self.forTurn(name, body, iter, turns) catch |e| {
                self.leaveFailed(reg);
                return e;
            };
            if (!go) {
                self.leave(reg);
                return;
            }
            try self.turnEnd(&lp, reg);
        }
    }

    fn forTurn(self: *Interp, name: []const u8, body: *Node, iter: *Iter, n: usize) Error!bool {
        const item = (try self.pull(iter)) orelse return false;
        try self.turn("for", n);
        // At the top level the name is bound as a `let` binds it: the
        // item is the turn's, and a name outlives the turn.
        try self.bind(name, item);
        self.in_turn = true;
        try self.bodyTurn(body);
        return true;
    }

    fn whileTurn(self: *Interp, cond: *Node, body: *Node, n: usize) Error!bool {
        var c: Value = undefined;
        try self.evalInto(cond, &c);
        if (!try self.condition(c, "while")) return false;
        try self.turn("while", n);
        self.in_turn = true;
        try self.bodyTurn(body);
        return true;
    }

    /// The stack a call costs is the host's, and a function that calls
    /// itself costs it once a level: so the nodes a call passes
    /// through are each worked out in a function of their own, small,
    /// and this only says which. One function with every case in it
    /// held room for all of them at every level (1.8 KB here, 14 to 22
    /// a level in all), which on moss, where a shell has 512 KB of
    /// stack, ended a recursion some thirty deep in a fault.
    ///
    /// An answer is written where it is wanted (`out`) and not handed
    /// back: handed back, each function on the way copied it, forty
    /// bytes and an error beside them, and the copying was more than
    /// half of what a small calculation cost. On an error `out` holds
    /// nothing that may be used.
    pub fn evalNode(self: *Interp, n: *Node) Error!Value {
        var v: Value = undefined;
        try self.evalInto(n, &v);
        return v;
    }

    fn evalInto(self: *Interp, n: *Node, out: *Value) Error!void {
        switch (n.*) {
            .block => |*stmts| return self.blockInto(stmts.*, out),
            .pipeline => |*p| return self.evalPipelineT(p, false, out),
            .call => |*c| return self.evalCallT(c, null, false, out),
            .callv => |*c| return self.evalCallvT(c, null, false, out),
            .lit => |*v| out.* = v.*,
            .var_ => |*name| return self.evalVar(name.*, out),
            .binop => |*b| return self.evalBinop(b, out),
            .match_ => |*m| return self.matchInto(m, false, out),
            .if_ => |*c| return self.evalIf(c.cond, c.then, c.else_, false, out),
            .let, .def, .for_, .while_ => {
                out.* = .nothing;
                return self.evalStmtRest(n);
            },
            else => return self.restInto(n, out),
        }
    }

    noinline fn restInto(self: *Interp, n: *Node, out: *Value) Error!void {
        out.* = try self.evalRest(n);
    }

    noinline fn matchInto(self: *Interp, m: *const Match, tail: bool, out: *Value) Error!void {
        out.* = try self.evalMatchT(m, tail);
    }

    fn evalVar(self: *Interp, name: []const u8, out: *Value) Error!void {
        const p = self.lookupPtr(name) orelse return self.unknownVar(name);
        out.* = p.*;
    }

    noinline fn evalIf(self: *Interp, cond: *Node, then: *Node, else_: ?*Node, tail: bool, out: *Value) Error!void {
        // The condition is worked out where the answer will be.
        try self.evalInto(cond, out);
        const yes = switch (out.*) {
            .bool => |b| b,
            else => return self.fail("if: condition is a {s}, not a bool", .{out.typeName()}),
        };
        if (yes) return if (tail) self.evalTail(then, out) else self.evalInto(then, out);
        const e = else_ orelse {
            out.* = .nothing;
            return;
        };
        return if (tail) self.evalTail(e, out) else self.evalInto(e, out);
    }

    /// The nodes a call seldom passes through on its way to another.
    noinline fn evalRest(self: *Interp, n: *Node) Error!Value {
        switch (n.*) {
            .block => |stmts| return self.evalBlock(stmts),
            .pipeline => |p| return self.evalPipeline(p),
            .call => |c| return self.evalCall(c, null),
            .callv => |c| return self.evalCallv(c, null),
            .lit => |v| return v,
            .word => |w| {
                if (self.row) |r| {
                    if (r.get(w)) |v| return v;
                }
                return .{ .str = w };
            },
            .var_ => |name| return self.lookup(name) orelse self.unknownVar(name),
            .interp => |parts| {
                var buf: std.ArrayList(u8) = .empty;
                for (parts) |part| switch (part) {
                    .text => |t| try buf.appendSlice(self.arena, t),
                    .var_ => |path| {
                        // `${name}`, or `${name.field.0}`: every part
                        // after the name is a field, as it is outside a
                        // string.
                        var segs = std.mem.splitScalar(u8, path, '.');
                        const name = segs.first();
                        var v = self.lookup(name) orelse return self.unknownVar(name);
                        v = try self.settle(v);
                        while (segs.next()) |seg| v = try self.fieldOf(v, seg);
                        try renderInline(v, self.arena, &buf);
                    },
                };
                return .{ .str = buf.items };
            },
            .field => |f| {
                const base = try self.made(f.base);
                return self.fieldOf(base, f.name);
            },
            .list => |items| {
                const vals = try self.valuesRaw(items.len);
                for (items, vals) |item, *slot| try self.madeInto(item, slot);
                return .{ .list = vals };
            },
            .record => |fields| {
                const keys = try rawAlloc(self.arena, []const u8, fields.len);
                const vals = try self.valuesRaw(fields.len);
                for (fields, keys, vals) |f, *k, *slot| {
                    k.* = f.key;
                    try self.madeInto(f.value, slot);
                }
                return .{ .record = .{ .keys = keys, .vals = vals } };
            },
            .binop => |*b| {
                var v: Value = undefined;
                try self.evalBinop(b, &v);
                return v;
            },
            .unop => |u| {
                const v = try self.made(u.operand);
                return switch (u.op) {
                    .not => .{ .bool = !(try self.condition(v, "not")) },
                    .neg => switch (v) {
                        .int => |i| .{ .int = std.math.negate(i) catch return self.fail(int_too_big, .{}) },
                        .float => |f| .{ .float = -f },
                        .exact => self.exactNeg(v),
                        else => self.fail("cannot negate a {s}", .{v.typeName()}),
                    },
                    .bit_not => switch (v) {
                        .int => |i| .{ .int = ~i },
                        else => self.fail("bit-not needs an int, got a {s}", .{v.typeName()}),
                    },
                };
            },
            .fn_ => |f| return self.makeClosure("fn", f.params, f.param_shapes, f.ret, f.body, f.implicit, f.src),
            .match_ => |m| return self.evalMatch(m),
            .shape_lit => |s| {
                const out = try self.arena.create(Shape);
                out.* = try self.resolveShape(s);
                return .{ .shape = out };
            },
            .try_ => |inner| {
                // A failing evaluation becomes an err, a value an ok — and
                // a result is already in that vocabulary: it passes through.
                const v = self.made(inner) catch |e| switch (e) {
                    Error.Runtime => {
                        // Being told to stop is not a failure to handle.
                        if (self.stopped) return e;
                        if (self.propagating) {
                            self.propagating = false;
                            return self.ret;
                        }
                        return self.mkResult(false, .{ .str = self.err_msg });
                    },
                    else => return e,
                };
                if (v == .result) return v;
                return self.mkResult(true, v);
            },
            .unwrap => |inner| {
                // What an `ok` holds comes out as it is: a list still
                // to be made stays one (`(read-lines f)? | filter …`).
                const v = try self.evalNode(inner);
                if (v != .result) return self.fail("?: needs a result, got a {s}", .{v.typeName()});
                if (v.result.ok) return v.result.val;
                self.ret = v;
                self.propagating = true;
                return Error.Runtime;
            },
            .let, .def, .if_, .for_, .while_ => return self.evalNode(n),
        }
    }

    pub fn mkResult(self: *Interp, ok: bool, v: Value) Error!Value {
        const r = try self.arena.create(Result);
        r.* = .{ .ok = ok, .val = v };
        return .{ .result = r };
    }

    // ---------------------------------------------------------- functions

    /// Build a closure in a box of its own: the tree copied, the locals
    /// of the enclosing function that the body names snapshotted, the
    /// current scope retained.
    noinline fn makeClosure(self: *Interp, name: []const u8, params: []const []const u8, param_shapes: []const ?Shape, ret: ?Shape, body: *Node, implicit: bool, src: []const u8) Error!Value {
        const scope = try self.cur();
        const b = try self.heap.create(Box);
        b.* = .{ .rc = 0, .arena = BoxArena.init(self.heap), .value = .nothing, .born = self.stamp() };
        const a = b.arena.allocator();
        const cl = try a.create(Closure);
        const ps = try a.alloc([]const u8, params.len);
        for (params, 0..) |p, i| ps[i] = try a.dupe(u8, p);
        const shapes = try a.alloc(?Shape, param_shapes.len);
        for (param_shapes, 0..) |s, i| shapes[i] = if (s) |sh| try dupShape(a, sh) else null;
        var caps: std.ArrayList(Capture) = .empty;
        if (self.frame != null) try self.captureInto(a, &caps, body, params, param_shapes, ret);
        cl.* = .{
            .box = b,
            .name = try a.dupe(u8, name),
            .params = ps,
            .param_shapes = shapes,
            .ret = if (ret) |r| try dupShape(a, r) else null,
            .body = try dupNode(a, body),
            .src = try a.dupe(u8, src),
            .captures = caps.items,
            .scope = scope,
            .implicit = implicit,
        };
        scope.rc += 1;
        b.value = .{ .func = cl };
        // Born on the dead list with no references: bound by the end of
        // the statement (a `let`, a record, a module) it is kept, else it
        // was a temporary — a block argument — and reclaim frees it.
        b.dead = true;
        b.next_dead = self.dead;
        self.dead = b;
        return b.value;
    }

    /// A handle for the host: born on the dead list like a closure, kept
    /// only if something binds it by the end of the statement — else
    /// `drop` runs at reclaim, so a socket nobody kept is closed.
    pub fn newHandle(self: *Interp, kind: []const u8, id: u64, ctx: *anyopaque, drop: *const fn (ctx: *anyopaque, kind: []const u8, id: u64) void) Error!Value {
        const b = try self.heap.create(Box);
        b.* = .{ .rc = 0, .arena = BoxArena.init(self.heap), .value = .nothing, .born = self.stamp() };
        const a = b.arena.allocator();
        const h = try a.create(Handle);
        h.* = .{ .box = b, .kind = try a.dupe(u8, kind), .id = id, .ctx = ctx, .drop = drop };
        b.value = .{ .handle = h };
        b.dead = true;
        b.next_dead = self.dead;
        self.dead = b;
        return b.value;
    }

    /// The host closed a handle itself: `drop` will not run again.
    pub fn closeHandle(self: *Interp, v: Value) void {
        _ = self;
        if (v == .handle) @constCast(v.handle).closed = true;
    }

    /// Every name the body uses that the running function has bound is
    /// copied into the closure (a snapshot: rebinding later changes
    /// nothing the closure sees).
    fn captureInto(self: *Interp, a: std.mem.Allocator, caps: *std.ArrayList(Capture), n: *const Node, params: []const []const u8, param_shapes: []const ?Shape, ret: ?Shape) Error!void {
        var ctx = CaptureCtx{ .it = self, .a = a, .caps = caps, .params = params };
        try ctx.shapesIn(param_shapes, ret);
        try ctx.walk(n);
    }

    const CaptureCtx = struct {
        it: *Interp,
        a: std.mem.Allocator,
        caps: *std.ArrayList(Capture),
        params: []const []const u8,

        fn name(c: *CaptureCtx, nm: []const u8) Error!void {
            for (c.params) |p| if (std.mem.eql(u8, p, nm)) return;
            for (c.caps.items) |cap| if (std.mem.eql(u8, cap.name, nm)) return;
            const f = c.it.frame orelse return;
            const v = f.get(nm) orelse return;
            try c.caps.append(c.a, .{ .name = try c.a.dupe(u8, nm), .value = try c.it.dupRetained(c.a, v) });
        }

        /// A `$name` in a shape is a name like any other.
        fn shapeNames(c: *CaptureCtx, s: Shape) Error!void {
            switch (s) {
                .ref => |r| try c.name(r),
                .list_of, .ok, .err => |inner| try c.shapeNames(inner.*),
                .record_of => |fields| for (fields) |f| try c.shapeNames(f.shape),
                .one_of => |alts| for (alts) |alt| try c.shapeNames(alt),
                else => {},
            }
        }

        fn shapesIn(c: *CaptureCtx, shapes: []const ?Shape, ret: ?Shape) Error!void {
            for (shapes) |maybe| if (maybe) |s| try c.shapeNames(s);
            if (ret) |r| try c.shapeNames(r);
        }

        fn walk(c: *CaptureCtx, n: *const Node) Error!void {
            switch (n.*) {
                .let => |l| {
                    if (l.shape) |s| try c.shapeNames(s);
                    try c.walk(l.expr);
                },
                .def => |d| {
                    try c.shapesIn(d.param_shapes, d.ret);
                    try c.walk(d.body);
                },
                .if_ => |i| {
                    try c.walk(i.cond);
                    try c.walk(i.then);
                    if (i.else_) |e| try c.walk(e);
                },
                .for_ => |f| {
                    try c.walk(f.iter);
                    try c.walk(f.body);
                },
                .while_ => |w| {
                    try c.walk(w.cond);
                    try c.walk(w.body);
                },
                .block => |stmts| for (stmts) |s| try c.walk(s),
                .pipeline => |p| for (p.stages) |s| try c.walk(s),
                .call => |cl| {
                    try c.name(cl.name);
                    for (cl.args) |x| try c.walk(x);
                },
                .callv => |cl| {
                    try c.walk(cl.callee);
                    for (cl.args) |x| try c.walk(x);
                },
                .lit => {},
                .word => {},
                .var_ => |v| try c.name(v),
                .interp => |parts| for (parts) |p| switch (p) {
                    .var_ => |v| try c.name(std.mem.sliceTo(v, '.')),
                    .text => {},
                },
                .field => |f| try c.walk(f.base),
                .list => |items| for (items) |x| try c.walk(x),
                .record => |fields| for (fields) |f| try c.walk(f.value),
                .binop => |b| {
                    try c.walk(b.lhs);
                    try c.walk(b.rhs);
                },
                .unop => |u| try c.walk(u.operand),
                .fn_ => |f| {
                    try c.shapesIn(f.param_shapes, f.ret);
                    try c.walk(f.body);
                },
                .match_ => |m| {
                    try c.walk(m.subject);
                    if (m.shape) |s| try c.shapeNames(s);
                    for (m.arms) |arm| {
                        if (arm.guard) |g| try c.walk(g);
                        try c.walk(arm.body);
                    }
                },
                .shape_lit => |s| try c.shapeNames(s),
                .try_, .unwrap => |inner| try c.walk(inner),
            }
        }
    };

    /// Call a function value: a fresh frame with its captures, its
    /// parameters (by position, or by the names the caller gives for a
    /// block argument) and `$in`; names resolve in the closure's scope.
    /// A `?` inside on an err returns that err from here.
    pub fn callValue(self: *Interp, fv: Value, args: []const Value, input: ?Value, names: ?[]const []const u8) Error!Value {
        return self.settle(try self.callLazy(fv, args, input, names));
    }

    /// `callValue`, with an answer that may be a list still to be made:
    /// a function whose last statement is a pipeline hands it on as it
    /// is, to be walked by whoever it was piped to.
    fn callLazy(self: *Interp, fv: Value, args: []const Value, input: ?Value, names: ?[]const []const u8) Error!Value {
        if (fv != .func) return self.fail("cannot call a {s}", .{fv.typeName()});
        var v: Value = undefined;
        try self.callInto(fv.func, args, if (input) |*x| x else null, names, &v);
        return v;
    }

    /// What is handed in by address (the input here, the answer
    /// everywhere) is read where it lies and never copied on the way.
    noinline fn callInto(self: *Interp, cl: *const Closure, args: []const Value, input: ?*const Value, names: ?[]const []const u8, out: *Value) Error!void {
        if (self.call_depth == self.limits.call_depth) return self.fail("{s}: calls nested more than {d} deep", .{ cl.name, self.limits.call_depth });
        if (@frameAddress() < (if (self.deep_floor != 0) self.deep_floor else self.limits.stack_floor)) return self.callDeeper(cl, args, input, names, out);
        self.call_depth += 1;
        defer {
            self.call_depth -= 1;
            if (self.call_depth == 0 and self.deep_spare != null) self.deepDone();
        }
        try self.poll();
        const outer_in = self.stage_in;
        self.stage_in = null;
        defer self.stage_in = outer_in;
        // A function whose last act is to call a function does not
        // wait for the answer: there is nothing left for it to do with
        // one. Its frame and its memory go, and the call is made from
        // here in its place, so a function that calls itself last
        // (`count ($n - 1) ($acc + 1)`) runs like a loop, as deep as it
        // likes, in the stack one call takes. What the next call is
        // given was made in the one that just ended, and is carried
        // over in the caller's memory, squeezed as a loop's names are.
        var carried = [1]Value{.nothing};
        var cur_fn = cl;
        var cur_args = args;
        var cur_in = input;
        var cur_names = names;
        var lp = self.loopBegin();
        var turns: usize = 0;
        while (true) : (turns += 1) {
            try self.callOnce(cur_fn, cur_args, cur_in, cur_names, out);
            if (!self.tail_asked) return;
            self.tail_asked = false;
            // `out` is what the next call takes: [function, input, args…].
            carried[0] = out.*;
            if (lp.home) |home| {
                if (self.stacks[home].since(lp.mark) > lp.limit) {
                    try self.compact(home, lp.mark, &carried);
                    lp.limit = 2 * self.stacks[home].since(lp.mark) + compact_slack;
                }
            }
            const next = carried[0].list;
            cur_fn = next[0].func;
            cur_in = if (next[1] == .nothing and !self.tail_had_input) null else &next[1];
            cur_args = next[2..];
            cur_names = null;
            // It is a loop, and bounded as one is.
            if (self.limits.loop_turns) |max| {
                if (turns + 1 == max) return self.fail("{s}: more than {d} calls one after another, each the last act of the one before (this host's limit on one loop; `limits` shows and changes it)", .{ cur_fn.name, max });
            }
            try self.poll();
        }
    }

    /// The stack has run low, and calls are still nesting: the next is
    /// made on a piece of stack taken from the host, and the piece is
    /// handed back when it returns. So how deep a function may call
    /// itself while it waits for the answer is a matter of memory the
    /// host is willing to give, and not of the stack a program was
    /// started with (which on moss is paid for whole at the start by
    /// every program, deep or not). The pieces double in size, so a
    /// recursion a little too deep for the stack costs a little, and
    /// one thousands deep does not spend itself on what each piece
    /// keeps back at its bottom.
    noinline fn callDeeper(self: *Interp, cl: *const Closure, args: []const Value, input: ?*const Value, names: ?[]const []const u8, out: *Value) Error!void {
        const src = self.host.stack orelse return self.tooDeep(cl, false);
        if (!can_hop) return self.tooDeep(cl, false);
        const want = (deep_first << @as(u2, @intCast(@min(self.deep_pieces, 3)))) + self.limits.stack_reserve;
        var piece: []align(16) u8 = undefined;
        if (self.deep_spare != null and self.deep_spare.?.len == want) {
            piece = self.deep_spare.?;
            self.deep_spare = null;
        } else {
            if (self.deep_bytes + want > self.limits.stack_room) return self.tooDeep(cl, true);
            piece = src.take(src.ctx, want) orelse return self.tooDeep(cl, true);
            std.debug.assert(piece.len == want);
        }
        // The lowest word of the piece is a mark: nothing below the
        // piece faults when a command goes deeper than was kept back
        // for it, as the page under the host's own stack does.
        const mark: *usize = @ptrCast(piece.ptr);
        mark.* = deep_mark;
        var job = DeepCall{ .it = self, .cl = cl, .args = args, .input = input, .names = names, .out = out };
        const was_floor = self.deep_floor;
        self.deep_floor = @intFromPtr(piece.ptr) + 64 + self.limits.stack_reserve;
        self.deep_pieces += 1;
        self.deep_bytes += want;
        onStack(@intFromPtr(piece.ptr) + piece.len, &DeepCall.run, &job);
        self.deep_floor = was_floor;
        self.deep_pieces -= 1;
        self.deep_bytes -= want;
        if (mark.* != deep_mark) @panic("msh: a call ran off the bottom of its piece of stack");
        // Kept for the next call that goes this deep, while calls are
        // still being made: a recursion that crosses from one piece to
        // the next a thousand times asks the host once.
        if (self.deep_spare) |old| src.give(src.ctx, old);
        self.deep_spare = piece;
        if (self.call_depth == 0) self.deepDone();
        if (job.err) |e| return e;
    }

    const deep_first: usize = 256 << 10;
    const deep_mark: usize = 0x6d73685f73746b21;

    const DeepCall = struct {
        it: *Interp,
        cl: *const Closure,
        args: []const Value,
        input: ?*const Value,
        names: ?[]const []const u8,
        out: *Value,
        err: ?Error = null,

        fn run(ctx: *anyopaque) callconv(.c) void {
            const j: *DeepCall = @ptrCast(@alignCast(ctx));
            j.it.callInto(j.cl, j.args, j.input, j.names, j.out) catch |e| {
                j.err = e;
            };
        }
    };

    /// The outermost call has returned: the piece kept ready goes back.
    fn deepDone(self: *Interp) void {
        const piece = self.deep_spare orelse return;
        self.deep_spare = null;
        if (self.host.stack) |src| src.give(src.ctx, piece);
    }

    noinline fn tooDeep(self: *Interp, cl: *const Closure, asked: bool) Error {
        if (asked) return self.fail("{s}: calls nested {d} deep, which is as deep as this host lets them go ({d} KB of stack beyond its own); a function whose last act is the call does not nest, however long it goes on", .{ cl.name, self.call_depth, self.limits.stack_room >> 10 });
        return self.fail("{s}: calls nested {d} deep, which is as deep as this program's stack goes; a function whose last act is the call does not nest, however long it goes on", .{ cl.name, self.call_depth });
    }

    /// One call: a frame, the call's own memory, the body. Answers the
    /// function's answer, or, with `tail_asked` set, the call it ended
    /// by asking for: a list of the function, its input and its
    /// arguments, copied out to the caller's memory like an answer.
    noinline fn callOnce(self: *Interp, cl: *const Closure, args: []const Value, input: ?*const Value, names: ?[]const []const u8, out: *Value) Error!void {
        const fr = try self.allocFrame();
        fr.carry = self.carry_call;
        const flat = self.flat_call;
        self.carry_call = false;
        self.flat_call = false;
        errdefer self.releaseFrame(fr);
        try fr.room(self.line, cl.captures.len + 1 + args.len);
        for (cl.captures) |*c| fr.push(c.name, &c.value);
        const no_input: Value = .nothing;
        fr.push("in", input orelse &no_input);
        if (cl.implicit) {
            const nms = names orelse &[_][]const u8{"it"};
            for (args, 0..) |*a, i| {
                if (i < nms.len) fr.push(nms[i], a);
            }
        } else {
            if (args.len != cl.params.len) return self.fail("{s}: {d} argument(s) expected, got {d}", .{ cl.name, cl.params.len, args.len });
            for (cl.params, args) |p, *a| fr.push(p, a);
        }
        const saved_frame = self.frame;
        const saved_scope = self.scope;
        const saved_row = self.row;
        self.frame = fr;
        self.scope = cl.scope;
        self.row = self.call_row;
        self.call_row = null;
        defer {
            self.frame = saved_frame;
            self.scope = saved_scope;
            self.row = saved_row;
            self.releaseFrame(fr);
        }
        // The call's own memory: given back when it returns, its answer
        // copied out to the caller first.
        if (flat) {
            // In the caller's own memory, which the caller is about to
            // leave with this answer (`reduce`, an item at a time).
            const was_turn = self.in_turn;
            self.in_turn = false;
            defer self.in_turn = was_turn;
            return self.callBody(cl, args, out) catch |e| {
                self.tail_asked = false;
                return e;
            };
        }
        const born = self.box_seq;
        const reg = self.enter();
        self.callBody(cl, args, out) catch |e| {
            self.tail_asked = false;
            self.leaveFailed(reg);
            return e;
        };
        return self.leaveKeepingAt(reg, out, born) catch |e| {
            self.tail_asked = false;
            return e;
        };
    }

    /// The last thing a function does is call `fv`: said to `callLazy`,
    /// which makes the call once this function has gone.
    fn tailTo(self: *Interp, cl: *const Closure, args: []const Value, input: ?*const Value, out: *Value) Error!void {
        const next = try self.valuesRaw(args.len + 2);
        next[0] = .{ .func = cl };
        next[1] = if (input) |v| v.* else .nothing;
        @memcpy(next[2..], args);
        self.tail_asked = true;
        self.tail_had_input = input != null;
        out.* = .{ .list = next };
    }

    /// A function's body, or the part of it whose value is the
    /// function's: a call there is the function's last act. The last
    /// statement of a block, either branch of an `if`, the arm a
    /// `match` takes, the last stage of a pipeline. Anything else is
    /// worked out as usual. A call inside a `try`, or one a `?` has
    /// still to look at, is not the last act.
    fn evalTail(self: *Interp, n: *Node, out: *Value) Error!void {
        switch (n.*) {
            .block => |*stmts| {
                if (stmts.len == 0) {
                    out.* = .nothing;
                    return;
                }
                for (stmts.*[0 .. stmts.len - 1]) |st| {
                    try self.evalStmt(st, out);
                    if (out.* == .seq or out.* == .result) try self.settleAt(out);
                }
                return self.evalTail(stmts.*[stmts.len - 1], out);
            },
            .if_ => |*c| return self.evalIf(c.cond, c.then, c.else_, true, out),
            .match_ => |*m| return self.matchInto(m, true, out),
            .pipeline => |*p| return self.evalPipelineT(p, true, out),
            .call => |*c| return self.evalCallT(c, null, true, out),
            .callv => |*c| return self.evalCallvT(c, null, true, out),
            // What `reduce` carries, added to: made where it is kept.
            .binop => |*b| return if (b.op == .add and b.lhs.* == .var_ and self.frame != null and self.frame.?.carry) self.evalBinopC(b, true, out) else self.evalBinop(b, out),
            else => return self.evalInto(n, out),
        }
    }

    /// Leave with an answer, and free the boxes made since `born` that
    /// the answer does not hold: the functions written as arguments,
    /// the handles nobody kept. They go now, not at the statement's
    /// end. All of the answer is looked through, old parts as well as
    /// new: a host command may answer with a list of its own that
    /// holds a function made a moment ago (a window's widgets do). And
    /// an answer can point into a box that is going (at a string
    /// written in a block's body, at what the block captured): those
    /// parts are copied out with the rest.
    fn leaveKeeping(self: *Interp, reg: Region, out: Value, born: u64) Error!Value {
        var v = out;
        try self.leaveKeepingAt(reg, &v, born);
        return v;
    }

    /// The same, with the answer where it is and left there.
    fn leaveKeepingAt(self: *Interp, reg: Region, out: *Value, born: u64) Error!void {
        if (self.dead == null or !self.anyDead(born)) return self.leaveWithAt(reg, out);
        return self.leaveFreeing(reg, out, born);
    }

    noinline fn leaveFreeing(self: *Interp, reg: Region, out: *Value, born: u64) Error!void {
        const from = self.kept.items.len;
        defer self.unkeep(from);
        self.keepRefs(out.*) catch return self.leaveWithAt(reg, out);
        const picked = self.pickDead(born);
        var y = self.youngOf(reg);
        y.going = self.going.items[picked..];
        self.moved_pieces.clearRetainingCapacity();
        const answer = self.lift(reg.parent, y, out.*) catch |e| {
            self.unpick(picked);
            self.leaveFailed(reg);
            return e;
        };
        self.leave(reg);
        self.freePicked(picked);
        out.* = answer;
    }

    noinline fn callBody(self: *Interp, cl: *const Closure, args: []const Value, out: *Value) Error!void {
        // Annotated parameters are checked in the function's own scope
        // (a `$Shape` in them is the function's, not the caller's).
        if (!cl.implicit) {
            for (cl.params, cl.param_shapes, args) |p, maybe, a| {
                const s = maybe orelse continue;
                if (try self.mismatch(a, s, p)) |why| return self.fail("{s}: {s}", .{ cl.name, why });
            }
        }
        // A function that says what it answers (`-> int`) has its
        // answer checked here, so it waits for it: no call is its last.
        (if (cl.ret == null) self.evalTail(cl.body, out) else self.evalInto(cl.body, out)) catch |e| {
            if (e != Error.Runtime or !self.propagating) return e;
            self.propagating = false;
            out.* = self.ret;
        };
        if (cl.ret) |r| {
            if (try self.mismatch(out.*, r, "return")) |why| return self.fail("{s}: {s}", .{ cl.name, why });
        }
    }

    fn allocFrame(self: *Interp) Error!*Frame {
        if (self.free_frames.items.len > 0) {
            const fr = self.free_frames.items[self.free_frames.items.len - 1];
            self.free_frames.items.len -= 1;
            return fr;
        }
        const fr = try self.line.create(Frame);
        fr.* = .{};
        self.frames_made += 1;
        return fr;
    }

    fn releaseFrame(self: *Interp, fr: *Frame) void {
        // Shortened, not cleared: clearing writes over what was there
        // in a build that checks, three lists a call.
        fr.names.items.len = 0;
        fr.vals.items.len = 0;
        fr.refs.items.len = 0;
        fr.carry = false;
        self.free_frames.append(self.line, fr) catch {}; // lost to the line, not leaked
    }

    /// Now and then, ask the host whether to stop. Called where a
    /// program can spend unbounded time: each call, each turn of a loop.
    fn poll(self: *Interp) Error!void {
        self.polls +%= 1;
        if (self.polls & 0xfff != 0) return;
        const ask = self.host.interrupted orelse return;
        if (!ask(self.host.ctx)) return;
        self.stopped = true;
        return self.fail("interrupted", .{});
    }

    /// One more turn of a loop: within the host's bound, and not stopped.
    fn turn(self: *Interp, what: []const u8, n: usize) Error!void {
        if (self.limits.loop_turns) |max| {
            if (n == max) return self.fail("{s}: more than {d} turns (this host's limit on one loop; `limits` shows and changes it)", .{ what, max });
        }
        return self.poll();
    }

    /// An unknown name, and when it is a known one with `-something`
    /// after it, what was probably meant.
    noinline fn unknownVar(self: *Interp, name: []const u8) Error {
        if (std.mem.indexOfScalar(u8, name, '-')) |dash| {
            if (self.lookup(name[0..dash]) != null) {
                return self.fail("unknown variable ${s} (to subtract from ${s}, put a space on each side of the `-`)", .{ name, name[0..dash] });
            }
        }
        return self.fail("unknown variable ${s}", .{name});
    }

    noinline fn evalCallv(self: *Interp, c: Callv, input: ?Value) Error!Value {
        var v: Value = undefined;
        try self.evalCallvT(&c, if (input) |*x| x else null, false, &v);
        return v;
    }

    noinline fn evalCallvT(self: *Interp, c: *const Callv, input: ?*const Value, tail: bool, out: *Value) Error!void {
        var f: Value = undefined;
        try self.evalInto(c.callee, &f);
        // `x | $f`: a function is called with the input; `$f` alone, or a
        // value that is not a function, is itself.
        if (c.args.len == 0) {
            if (f == .func and input != null) return if (tail) self.tailTo(f.func, &.{}, input, out) else self.callInto(f.func, &.{}, input, null, out);
            out.* = f;
            return;
        }
        // `$a -1` is a call of `$a` with one argument. When `$a` is
        // no function, that is rarely what was meant.
        if (f == .int or f == .float) return self.fail("cannot call a {s}: a value followed by more is a call of it with arguments (for arithmetic, put a space on each side of the operator)", .{f.typeName()});
        const args = try self.valuesRaw(c.args.len);
        for (c.args, args) |a, *slot| try self.madeInto(a, slot);
        if (f != .func) return self.fail("cannot call a {s}", .{f.typeName()});
        if (tail) return self.tailTo(f.func, args, input, out);
        return self.callInto(f.func, args, input, null, out);
    }

    // -------------------------------------------------------------- match

    const Bind = struct { name: []const u8, value: Value };

    noinline fn evalMatch(self: *Interp, m: Match) Error!Value {
        return self.evalMatchT(&m, false);
    }

    noinline fn evalMatchT(self: *Interp, m: *const Match, tail: bool) Error!Value {
        const subject = try self.made(m.subject);
        // `match v: shape { … }`: the subject must have the shape, and the
        // arms must cover it — checked here, where the shape is known,
        // before any arm is tried, so a missing case is reported whether
        // or not it is the case that arrived.
        if (m.shape) |s| {
            const shape = try self.resolveShape(s);
            if (try self.mismatch(subject, shape, "subject")) |why| return self.fail("match: {s}", .{why});
            var pats = try self.arena.alloc(*const Pattern, m.arms.len);
            var n: usize = 0;
            for (m.arms) |*arm| {
                if (arm.guard != null) continue;
                pats[n] = &arm.pat;
                n += 1;
            }
            if (try self.uncovered(shape, pats[0..n])) |missing| {
                return self.fail("match: the arms do not cover {s}", .{try missing.text(self.arena)});
            }
        }
        var binds: std.ArrayList(Bind) = .empty;
        for (m.arms) |arm| {
            binds.clearRetainingCapacity();
            if (!try self.matchPattern(&arm.pat, subject, &binds)) continue;
            for (binds.items) |b| try self.bind(b.name, b.value);
            if (arm.guard) |g| {
                if (!try self.condition(try self.evalNode(g), "match guard")) continue;
            }
            var v: Value = undefined;
            try (if (tail) self.evalTail(arm.body, &v) else self.evalInto(arm.body, &v));
            return v;
        }
        var buf: std.ArrayList(u8) = .empty;
        try renderInline(subject, self.arena, &buf);
        return self.fail("match: no arm matches {s}", .{buf.items});
    }

    noinline fn matchPattern(self: *Interp, pat: *const Pattern, v: Value, binds: *std.ArrayList(Bind)) Error!bool {
        switch (pat.*) {
            .wild => return true,
            .bind => |name| {
                try binds.append(self.arena, .{ .name = name, .value = v });
                return true;
            },
            .lit => |l| {
                // An exact number is equal to the int it is: `2 =>`
                // matches `(exact "4/2")`, worked out as `==` is.
                if (v == .exact and l == .int) {
                    var sc = self.exactScratch();
                    defer sc.deinit();
                    return try self.exactOrder(sc.allocator(), v, l, "match") == .eq;
                }
                if (v == .exact and l == .float) return self.fail("match: {s}", .{float_not_exact});
                return valueEql(l, v);
            },
            .ok => |inner| return v == .result and v.result.ok and try self.matchPattern(inner, v.result.val, binds),
            .err => |inner| return v == .result and !v.result.ok and try self.matchPattern(inner, v.result.val, binds),
            .list => |lp| {
                const items: []const Value = switch (v) {
                    .list => |l| l,
                    .table => |t| blk: {
                        const rs = try self.arena.alloc(Value, t.rows.len);
                        for (rs, 0..) |*r, i| r.* = .{ .record = t.row(i) };
                        break :blk rs;
                    },
                    else => return false,
                };
                if (lp.has_rest) {
                    if (items.len < lp.items.len) return false;
                } else if (items.len != lp.items.len) return false;
                for (lp.items, 0..) |*ip, i| {
                    if (!try self.matchPattern(ip, items[i], binds)) return false;
                }
                if (lp.rest) |name| try binds.append(self.arena, .{ .name = name, .value = .{ .list = items[lp.items.len..] } });
                return true;
            },
            .record => |fps| {
                if (v != .record) return false;
                for (fps) |fp| {
                    const fv = v.record.get(fp.key) orelse return false;
                    if (fp.pat) |*sub| {
                        if (!try self.matchPattern(sub, fv, binds)) return false;
                    } else try binds.append(self.arena, .{ .name = fp.key, .value = fv });
                }
                return true;
            },
        }
    }

    // ---------------------------------------------------------- operators

    noinline fn fieldOf(self: *Interp, base: Value, name: []const u8) Error!Value {
        switch (base) {
            .record => |r| return r.get(name) orelse self.fail("no field '{s}'", .{name}),
            .table => |t| {
                if (std.fmt.parseInt(usize, name, 10)) |i| {
                    if (i >= t.rows.len) return self.fail("row {d} out of range", .{i});
                    return .{ .record = t.row(i) };
                } else |_| {}
                const ci = t.col(name) orelse return self.fail("no column '{s}'", .{name});
                const vals = try self.arena.alloc(Value, t.rows.len);
                for (t.rows, 0..) |r, i| vals[i] = r[ci];
                return .{ .list = vals };
            },
            .list => |l| {
                const i = std.fmt.parseInt(usize, name, 10) catch return self.fail("list index expected, got '{s}'", .{name});
                if (i >= l.len) return self.fail("index {d} out of range", .{i});
                return l[i];
            },
            else => return self.fail("cannot take .{s} of a {s}", .{ name, base.typeName() }),
        }
    }

    fn evalBinop(self: *Interp, b: *const BinOp, out: *Value) Error!void {
        // Short-circuit logic first.
        switch (b.op) {
            .@"and", .@"or" => return self.evalLogic(b, out),
            else => return self.evalBinopC(b, false, out),
        }
    }

    noinline fn evalLogic(self: *Interp, b: *const BinOp, out: *Value) Error!void {
        const word: []const u8 = if (b.op == .@"and") "and" else "or";
        try self.evalInto(b.lhs, out);
        const l = try self.condition(out.*, word);
        if (l == (b.op == .@"or")) {
            out.* = .{ .bool = l };
            return;
        }
        try self.evalInto(b.rhs, out);
        // Not in one step: the answer would be begun before the
        // condition had been read out of the same place.
        const r = try self.condition(out.*, word);
        out.* = .{ .bool = r };
    }

    /// `carry`: what this answers is kept by whoever is waiting (a name
    /// a loop binds each turn, what a function hands to its last call,
    /// what `reduce` carries), so a list or a string that has to be
    /// made anew is made there, with room to grow.
    noinline fn evalBinopC(self: *Interp, b: *const BinOp, carry: bool, out: *Value) Error!void {
        var l: Value = undefined;
        var r: Value = undefined;
        try self.madeInto(b.lhs, &l);
        try self.madeInto(b.rhs, &r);
        // Two ints, which is most of what a program calculates.
        if (l == .int and r == .int) ints: {
            const x = l.int;
            const y = r.int;
            switch (b.op) {
                .add, .sub, .mul => {
                    const ans = switch (b.op) {
                        .add => @addWithOverflow(x, y),
                        .sub => @subWithOverflow(x, y),
                        else => @mulWithOverflow(x, y),
                    };
                    if (ans[1] != 0) return self.fail(int_too_big, .{});
                    out.* = .{ .int = ans[0] };
                },
                .div, .mod => {
                    // Nothing to divide by, or the one answer that does
                    // not fit: said by the long way round.
                    if (y == 0 or y == -1) break :ints;
                    out.* = .{ .int = if (b.op == .div) @divTrunc(x, y) else @rem(x, y) };
                },
                .eq => out.* = .{ .bool = x == y },
                .ne => out.* = .{ .bool = x != y },
                .lt => out.* = .{ .bool = x < y },
                .le => out.* = .{ .bool = x <= y },
                .gt => out.* = .{ .bool = x > y },
                .ge => out.* = .{ .bool = x >= y },
                else => break :ints,
            }
            return;
        }
        return self.binopSlow(b, &l, &r, carry, out);
    }

    noinline fn binopSlow(self: *Interp, b: *const BinOp, l: *const Value, r: *const Value, carry: bool, out: *Value) Error!void {
        out.* = if (b.op == .add) try self.addValues(l.*, r.*, carry) else try self.binopValues(b, l.*, r.*);
    }

    noinline fn addValues(self: *Interp, l: Value, r: Value, carry: bool) Error!Value {
        // The numeric tower: two ints stay int; if either side is
        // a float the other is promoted and the result is float.
        if (l == .int and r == .int) return .{ .int = std.math.add(i64, l.int, r.int) catch return self.fail(int_too_big, .{}) };
        if (l == .exact or r == .exact) return self.exactBinop(.add, l, r);
        if (isNumber(l) and isNumber(r)) return .{ .float = asFloat(l) + asFloat(r) };
        if (l == .str and r == .str) return .{ .str = try self.addBytes(l.str, r.str, carry) };
        if (l == .bytes and r == .bytes) return .{ .bytes = try self.addBytes(l.bytes, r.bytes, carry) };
        if (l == .list and r == .list) return .{ .list = try self.addItems(l.list, r.list, carry) };
        // Lists concatenate; a table (what `map` over records or a
        // `where` yields) joins as its rows, so a view can put
        // literal children beside mapped ones.
        if ((l == .list or l == .table) and (r == .list or r == .table)) {
            return .{ .list = try std.mem.concat(self.arena, Value, &.{ try self.itemsOf(l, "+"), try self.itemsOf(r, "+") }) };
        }
        return self.fail("cannot add a {s} and a {s}", .{ l.typeName(), r.typeName() });
    }

    /// One list after another. Into the room after the first when it
    /// has some and is the longest of its buffer; else a new buffer
    /// with room, here or (`carry`) where the answer will be kept.
    fn addItems(self: *Interp, l: []const Value, r: []const Value, carry: bool) Error![]const Value {
        const total = l.len + r.len;
        if (l.len > 0) if (self.growOf(@intFromPtr(l.ptr))) |g| {
            if (g.box == null and g.used == l.len and total <= g.cap) switch (self.near(g.ptr)) {
                .no => {},
                .current => {
                    @memcpy(@constCast(l.ptr)[l.len..total], r);
                    g.used = total;
                    return l.ptr[0..total];
                },
                .parent => {
                    // What is added was made here and is going to
                    // live there: it is copied over, as an answer is.
                    const pa = self.stacks[self.trail[self.depth - 2].stack].allocator();
                    const y = self.curYoung();
                    for (@constCast(l.ptr)[l.len..total], r) |*d, x| d.* = try self.lift(pa, y, x);
                    g.used = total;
                    return l.ptr[0..total];
                },
            };
        };
        const there = carry and self.parentOpen();
        const a = if (there) self.stacks[self.trail[self.depth - 2].stack].allocator() else self.arena;
        const cap = total + @max(8, total / 4);
        const buf = try a.alloc(Value, cap);
        if (there) {
            const y = self.curYoung();
            for (buf[0..l.len], l) |*d, x| d.* = try self.lift(a, y, x);
            for (buf[l.len..total], r) |*d, x| d.* = try self.lift(a, y, x);
        } else {
            @memcpy(buf[0..l.len], l);
            @memcpy(buf[l.len..total], r);
        }
        self.growAdd(@intFromPtr(buf.ptr), cap, total, null);
        return buf[0..total];
    }

    /// The same for text and bytes, which hold nothing to copy over.
    fn addBytes(self: *Interp, l: []const u8, r: []const u8, carry: bool) Error![]const u8 {
        const total = l.len + r.len;
        if (l.len > 0) if (self.growOf(@intFromPtr(l.ptr))) |g| {
            if (g.box == null and g.used == l.len and total <= g.cap and self.near(g.ptr) != .no) {
                @memcpy(@constCast(l.ptr)[l.len..total], r);
                g.used = total;
                return l.ptr[0..total];
            }
        };
        const there = carry and self.parentOpen();
        const a = if (there) self.stacks[self.trail[self.depth - 2].stack].allocator() else self.arena;
        const cap = total + @max(32, total / 4);
        const buf = try a.alloc(u8, cap);
        @memcpy(buf[0..l.len], l);
        @memcpy(buf[l.len..total], r);
        self.growAdd(@intFromPtr(buf.ptr), cap, total, null);
        return buf[0..total];
    }

    /// `let x = $x + …` at the top level: the name's value is in a box,
    /// and so is the room. What is added goes into the box after what
    /// is there, and the name is the longer value; a box that another
    /// name shares, and anything that is not a list or a string added
    /// to its like, is bound the usual way. True when it was done.
    fn boxAppend(self: *Interp, name: []const u8, slot: *Scope.Slot, r: Value) Error!bool {
        const b = slot.box orelse return false;
        if (b.rc != 1 or b.scratch) return false;
        switch (slot.value) {
            .list => |old| {
                if (r != .list) return false;
                const total = old.len + r.list.len;
                if (self.growOf(@intFromPtr(old.ptr))) |g| {
                    if (g.box == b and g.used == old.len and total <= g.cap and old.len > 0) {
                        const dst = @constCast(old.ptr)[0..total];
                        for (dst[old.len..], r.list) |*d, x| d.* = try self.dupRetained(b.arena.allocator(), x);
                        g.used = total;
                        slot.value = .{ .list = dst };
                        b.value = slot.value;
                        return true;
                    }
                }
                // No room: a new box with some, and the old one goes
                // when this turn does.
                const nb = try self.heap.create(Box);
                nb.* = .{ .rc = 1, .arena = BoxArena.init(self.heap), .value = .nothing, .born = self.stamp() };
                errdefer {
                    nb.arena.deinit();
                    self.heap.destroy(nb);
                }
                const a = nb.arena.allocator();
                const cap = total + @max(8, total / 4);
                const dst = try a.alloc(Value, cap);
                var done: usize = 0;
                errdefer for (dst[0..done]) |x| self.releaseValue(x);
                for (old) |x| {
                    dst[done] = try self.dupRetained(a, x);
                    done += 1;
                }
                for (r.list) |x| {
                    dst[done] = try self.dupRetained(a, x);
                    done += 1;
                }
                nb.value = .{ .list = dst[0..total] };
                try self.bindSlot(name, nb.value, nb);
                self.growAdd(@intFromPtr(dst.ptr), cap, total, nb);
                return true;
            },
            .str => |old| {
                if (r != .str) return false;
                const total = old.len + r.str.len;
                if (self.growOf(@intFromPtr(old.ptr))) |g| {
                    if (g.box == b and g.used == old.len and total <= g.cap and old.len > 0) {
                        @memcpy(@constCast(old.ptr)[old.len..total], r.str);
                        g.used = total;
                        slot.value = .{ .str = old.ptr[0..total] };
                        b.value = slot.value;
                        return true;
                    }
                }
                const nb = try self.heap.create(Box);
                nb.* = .{ .rc = 1, .arena = BoxArena.init(self.heap), .value = .nothing, .born = self.stamp() };
                errdefer {
                    nb.arena.deinit();
                    self.heap.destroy(nb);
                }
                const cap = total + @max(32, total / 4);
                const dst = try nb.arena.allocator().alloc(u8, cap);
                @memcpy(dst[0..old.len], old);
                @memcpy(dst[old.len..total], r.str);
                nb.value = .{ .str = dst[0..total] };
                try self.bindSlot(name, nb.value, nb);
                self.growAdd(@intFromPtr(dst.ptr), cap, total, nb);
                return true;
            },
            else => return false,
        }
    }

    // ------------------------------------------------- exact numbers
    //
    // Each step on exact numbers works in a scratch arena of its own
    // (`exactScratch`): the big numbers it makes and drops are let go
    // when it ends, and only its answer, flat, is copied into the
    // line's memory. Nothing a script holds points into a scratch.

    /// Where one step on exact numbers works. The caller `deinit`s it.
    pub fn exactScratch(self: *Interp) std.heap.ArenaAllocator {
        return std.heap.ArenaAllocator.init(self.heap);
    }

    /// The line fails for a calculator's refusal, in words.
    pub noinline fn exactFail(self: *Interp, what: []const u8, e: calc.Error) Error {
        return switch (e) {
            error.OutOfMemory => Error.OutOfMemory,
            error.DivideByZero => self.fail("{s}: division by zero", .{what}),
            error.NotReal => self.fail("{s}: the answer is not a real number", .{what}),
            error.Undecidable => self.fail("{s}: cannot tell: a value could not be told apart from zero, or from the edge it was being taken to, with as many digits as this works to", .{what}),
            error.TooLarge => self.fail("{s}: too large to work with exactly (a fraction past {d} bits, an expression past {d} steps or 400 deep, or a step past 2^40 bits); write it out with exact-write and start again from its digits", .{ what, calc.max_bits, calc.max_flat_nodes }),
            error.Syntax => self.fail("{s}: not an exact number", .{what}),
            error.NoAnswer => self.fail("{s}: `ans` has no value here", .{what}),
        };
    }

    pub const float_not_exact = "a float is not exact (0.1 as a float is not one tenth): write the number as text, exact \"0.1\", or make the exact number a float with `float`";

    /// A value as an exact number's value, in `a`: an exact number's
    /// own, an int's exactly, and (`text`: a command's argument) a
    /// text's in the calculator's syntax. A float is refused, saying
    /// why: it is not the number it was written as.
    pub fn exactOf(self: *Interp, a: std.mem.Allocator, v: Value, what: []const u8, text: bool) Error!calc.Val {
        switch (v) {
            .exact => |x| return calc.unflatten(a, x) catch |e| self.exactFail(what, e),
            .int => |i| return calc.fromInt(a, i) catch |e| self.exactFail(what, e),
            .float => return self.fail("{s}: {s}", .{ what, float_not_exact }),
            .str => |s| if (text) {
                var at: usize = 0;
                return calc.eval(a, s, &at) catch |e| switch (e) {
                    error.Syntax => self.fail("{s}: not a number: \"{s}\" (it stops making sense at byte {d})", .{ what, s, at }),
                    else => self.exactFail(what, e),
                };
            },
            else => {},
        }
        return self.fail("{s}: needs an exact number or an int, got a {s}", .{ what, v.typeName() });
    }

    /// A calculator's value as an exact number, in the line's memory.
    pub fn exactValue(self: *Interp, scratch: std.mem.Allocator, v: calc.Val, what: []const u8) Error!Value {
        calc.check(scratch, v) catch |e| return self.exactFail(what, e);
        const flat = calc.flatten(scratch, v) catch |e| return self.exactFail(what, e);
        return .{ .exact = try rawDupe(self.arena, u8, flat) };
    }

    /// Two exact numbers (or one and an int) against each other: right,
    /// or the line fails saying it cannot tell. Never a guess.
    fn exactOrder(self: *Interp, a: std.mem.Allocator, l: Value, r: Value, what: []const u8) Error!std.math.Order {
        if (l == .exact and r == .exact and std.mem.eql(u8, l.exact, r.exact)) return .eq;
        const x = try self.exactOf(a, l, what, false);
        const y = try self.exactOf(a, r, what, false);
        return calc.compare(a, x, y) catch |e| switch (e) {
            error.Undecidable => self.fail("{s}: cannot tell these exact numbers apart: they agree to as many digits as this works to (about 1,200) and may be equal", .{what}),
            else => self.exactFail(what, e),
        };
    }

    fn opWord(op: Op) []const u8 {
        return switch (op) {
            .eq => "==",
            .ne => "!=",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .mod => "%",
            else => for (bit_words) |w| {
                if (w.op == op) break w.word;
            } else @tagName(op),
        };
    }

    /// An operator with an exact number on one side or both. An int on
    /// the other side is that number exactly; a float is refused.
    noinline fn exactBinop(self: *Interp, op: Op, l: Value, r: Value) Error!Value {
        const word = opWord(op);
        const cmp = switch (op) {
            .eq, .ne, .lt, .le, .gt, .ge => true,
            else => false,
        };
        const numeric = (l == .exact or l == .int or l == .float) and (r == .exact or r == .int or r == .float);
        if (!numeric) {
            if ((op == .eq or op == .ne) and (l == .nothing or r == .nothing)) return .{ .bool = op == .ne };
            if (op == .eq or op == .ne) return self.fail("cannot compare a {s} with a {s}", .{ l.typeName(), r.typeName() });
            if (cmp) return self.fail("cannot order a {s} against a {s}", .{ l.typeName(), r.typeName() });
            if (op == .add) return self.fail("cannot add a {s} and a {s}", .{ l.typeName(), r.typeName() });
            return self.fail("arithmetic needs numbers, got a {s} and a {s}", .{ l.typeName(), r.typeName() });
        }
        if (l == .float or r == .float) return self.fail("{s} of a float and an exact number: {s}", .{ word, float_not_exact });
        var sc = self.exactScratch();
        defer sc.deinit();
        const a = sc.allocator();
        if (cmp) {
            const c = try self.exactOrder(a, l, r, word);
            return .{ .bool = switch (op) {
                .eq => c == .eq,
                .ne => c != .eq,
                .lt => c == .lt,
                .le => c != .gt,
                .gt => c == .gt,
                .ge => c != .lt,
                else => unreachable,
            } };
        }
        const x = try self.exactOf(a, l, word, false);
        const y = try self.exactOf(a, r, word, false);
        const v: calc.Val = switch (op) {
            .add => calc.vAdd(a, x, y),
            .sub => calc.vSub(a, x, y),
            .mul => calc.vMul(a, x, y),
            .div => calc.vDiv(a, x, y),
            // As `%` on ints: what is left over after the whole number
            // of times toward zero, so it has the sign of the left side.
            .mod => blk: {
                const q = calc.vDiv(a, x, y) catch |e| break :blk e;
                const t = calc.toWhole(a, q, .trunc) catch |e| break :blk e;
                const m = calc.vMul(a, t, y) catch |e| break :blk e;
                break :blk calc.vSub(a, x, m);
            },
            else => return self.fail("{s} needs two ints, got a {s} and a {s}", .{ word, l.typeName(), r.typeName() }),
        } catch |e| return self.exactFail(word, e);
        return self.exactValue(a, v, word);
    }

    noinline fn exactNeg(self: *Interp, v: Value) Error!Value {
        var sc = self.exactScratch();
        defer sc.deinit();
        const a = sc.allocator();
        const x = try self.exactOf(a, v, "-", false);
        return self.exactValue(a, calc.vNeg(a, x) catch |e| return self.exactFail("-", e), "-");
    }

    /// `int`, `float`, `round`, `floor` and `ceil` of an exact number.
    noinline fn exactConvert(self: *Interp, verb: []const u8, x: []const u8) Error!Value {
        var sc = self.exactScratch();
        defer sc.deinit();
        const a = sc.allocator();
        const v = calc.unflatten(a, x) catch |e| return self.exactFail(verb, e);
        if (std.mem.eql(u8, verb, "float")) {
            const f = calc.toFloat(a, v) catch |e| switch (e) {
                error.OutOfMemory => return Error.OutOfMemory,
                error.TooLarge => return try self.mkResult(false, .{ .str = "too large for a float" }),
                else => return try self.mkResult(false, .{ .str = "cannot tell which float is nearest: the value is too near half way between two" }),
            };
            return try self.mkResult(true, .{ .float = f });
        }
        if (std.mem.eql(u8, verb, "int")) {
            // As text is: a whole number is its int, anything else is
            // not one (round, floor or ceil say which to take).
            if (calc.flatInt(x)) |i| return try self.mkResult(true, .{ .int = i });
            const w = calc.writeVal(a, v, exact_figures) catch |e| return self.exactFail(verb, e);
            const whole = v.isRational() and v.q.isWhole();
            return try self.mkResult(false, .{ .str = try std.fmt.allocPrint(self.arena, "{s}: {s}", .{ if (whole) "too large for an int" else "not a whole number", w.text }) });
        }
        const r: calc.Rounding = if (std.mem.eql(u8, verb, "round")) .round else if (std.mem.eql(u8, verb, "floor")) .floor else .ceil;
        const w = calc.toWhole(a, v, r) catch |e| return self.exactFail(verb, e);
        return self.exactValue(a, w, verb);
    }

    noinline fn binopValues(self: *Interp, b: *const BinOp, l: Value, r: Value) Error!Value {
        if (l == .exact or r == .exact) return self.exactBinop(b.op, l, r);
        switch (b.op) {
            .eq, .ne => {
                const same = if (isNumber(l) and isNumber(r)) blk: {
                    // Across the tower: `2 == 2.0`. Two ints compare
                    // exactly; a float on either side compares as float.
                    break :blk if (l == .int and r == .int) l.int == r.int else asFloat(l) == asFloat(r);
                } else blk: {
                    if (std.meta.activeTag(l) != std.meta.activeTag(r) and l != .nothing and r != .nothing)
                        return self.fail("cannot compare a {s} with a {s}", .{ l.typeName(), r.typeName() });
                    break :blk valueEql(l, r);
                };
                return .{ .bool = if (b.op == .eq) same else !same };
            },
            .lt, .le, .gt, .ge => {
                const c = compareValues(l, r) orelse return self.fail("cannot order a {s} against a {s}", .{ l.typeName(), r.typeName() });
                return .{ .bool = switch (b.op) {
                    .lt => c == .lt,
                    .le => c != .gt,
                    .gt => c == .gt,
                    .ge => c != .lt,
                    else => unreachable,
                } };
            },
            .add => return self.addValues(l, r, false),
            .bit_and, .bit_or, .bit_xor, .shift_left, .shift_right => {
                const word = for (bit_words) |w| {
                    if (w.op == b.op) break w.word;
                } else unreachable;
                if (l != .int or r != .int) return self.fail("{s} needs two ints, got a {s} and a {s}", .{ word, l.typeName(), r.typeName() });
                switch (b.op) {
                    .bit_and => return .{ .int = l.int & r.int },
                    .bit_or => return .{ .int = l.int | r.int },
                    .bit_xor => return .{ .int = l.int ^ r.int },
                    else => {},
                }
                if (r.int < 0 or r.int > 63) return self.fail("{s}: {d} places; an int has 64 bits, so 0 to 63", .{ word, r.int });
                const by: u6 = @intCast(r.int);
                // Right keeps the sign. Left must keep every bit: one
                // pushed off the end is an answer that does not fit.
                if (b.op == .shift_right) return .{ .int = l.int >> by };
                const out = l.int << by;
                if (out >> by != l.int) return self.fail(int_too_big, .{});
                return .{ .int = out };
            },
            .sub, .mul, .div, .mod => {
                // Two ints: integer arithmetic (division truncates). One or
                // both floats: the tower promotes to float. `int` and
                // `float` still convert a number explicitly.
                if (l == .int and r == .int) {
                    if ((b.op == .div or b.op == .mod) and r.int == 0) return self.fail("division by zero", .{});
                    // An answer that does not fit is an error, as every
                    // other wrong answer is: these wrapped round in
                    // silence, and the least int divided by -1 ended the
                    // program (2026-12-08, found writing docs/msh.md).
                    return .{ .int = switch (b.op) {
                        .sub => std.math.sub(i64, l.int, r.int) catch return self.fail(int_too_big, .{}),
                        .mul => std.math.mul(i64, l.int, r.int) catch return self.fail(int_too_big, .{}),
                        .div => std.math.divTrunc(i64, l.int, r.int) catch return self.fail(int_too_big, .{}),
                        .mod => if (r.int == -1) 0 else @rem(l.int, r.int),
                        else => unreachable,
                    } };
                }
                if (!isNumber(l) or !isNumber(r)) return self.fail("arithmetic needs numbers, got a {s} and a {s}", .{ l.typeName(), r.typeName() });
                const lf = asFloat(l);
                const rf = asFloat(r);
                if ((b.op == .div or b.op == .mod) and rf == 0) return self.fail("division by zero", .{});
                return .{ .float = switch (b.op) {
                    .sub => lf - rf,
                    .mul => lf * rf,
                    .div => lf / rf,
                    .mod => @rem(lf, rf),
                    else => unreachable,
                } };
            },
            else => unreachable,
        }
    }

    noinline fn evalPipeline(self: *Interp, p: Pipeline) Error!Value {
        var v: Value = undefined;
        try self.evalPipelineT(&p, false, &v);
        return v;
    }

    /// `tail`: the pipeline's value is the running function's, so its
    /// last stage, when it is a call of a function, is the function's
    /// last act (see `evalTail`).
    fn evalPipelineT(self: *Interp, p: *const Pipeline, tail: bool, out: *Value) Error!void {
        // One stage and nowhere to send it: the stage is the pipeline
        // (every call written as a statement is one of these).
        if (p.stages.len == 1 and p.redirect == null) {
            const stage = p.stages[0];
            switch (stage.*) {
                .call => |*c| return self.evalCallT(c, null, tail, out),
                .callv => |*c| return self.evalCallvT(c, null, tail, out),
                .unwrap => {},
                else => return if (tail) self.evalTail(stage, out) else self.evalInto(stage, out),
            }
        }
        out.* = try self.pipelineStages(p, tail);
    }

    noinline fn pipelineStages(self: *Interp, p: *const Pipeline, tail: bool) Error!Value {
        // What the stage before answered, and what this one does: two
        // places, since a stage reads the one while it writes the other.
        var prev: Value = undefined;
        var have = false;
        // What came down the pipe is `$in` for the length of the stage
        // it came to: in a calculation (`5 | $in + 1`), and in a
        // command's arguments, which are worked out here before the
        // command is called. The first stage has what was there already
        // (a function's own input, inside one).
        const outer_in = self.stage_in;
        defer self.stage_in = outer_in;
        for (p.stages, 0..) |stage, i| {
            const input: ?*const Value = if (have) &prev else null;
            if (have) self.stage_in = &prev;
            const last = tail and p.redirect == null and i + 1 == p.stages.len;
            var v: Value = undefined;
            switch (stage.*) {
                .call => |*c| try self.evalCallT(c, input, last, &v),
                .callv => |*c| try self.evalCallvT(c, input, last, &v),
                .unwrap => |inner| v = try self.unwrapStage(stage, inner, if (have) prev else null),
                // A `match` or a bracketed pipeline standing as the
                // last stage: the function's last act may be inside it.
                else => try (if (last) self.evalTail(stage, &v) else self.evalInto(stage, &v)),
            }
            prev = v;
            have = true;
        }
        if (self.tail_asked) return prev;
        if (!have) return .nothing;
        if (p.redirect) |path| return self.redirectTo(prev, path);
        return prev;
    }

    noinline fn unwrapStage(self: *Interp, stage: *Node, inner: *Node, input: ?Value) Error!Value {
        return switch (inner.*) {
            .call => |c| self.unwrapValue(try self.evalCall(c, input)),
            .callv => |c| self.unwrapValue(try self.evalCallv(c, input)),
            else => self.evalNode(stage),
        };
    }

    noinline fn redirectTo(self: *Interp, v: Value, path: []const u8) Error!Value {
        var text: std.ArrayList(u8) = .empty;
        try render(v, self.arena, &text);
        const args = [_]Value{ .{ .str = path }, .{ .str = text.items } };
        return (try self.host.call(self.host.ctx, self, "save", &args, null)) orelse
            return self.fail("cannot redirect: no save command", .{});
    }

    fn unwrapValue(self: *Interp, v: Value) Error!Value {
        if (v != .result) return self.fail("?: needs a result, got a {s}", .{v.typeName()});
        if (v.result.ok) return v.result.val;
        self.ret = v;
        self.propagating = true;
        return Error.Runtime;
    }

    noinline fn evalCall(self: *Interp, c: Call, input: ?Value) Error!Value {
        var v: Value = undefined;
        var call = c;
        try self.evalCallT(&call, if (input) |*x| x else null, false, &v);
        return v;
    }

    noinline fn evalCallT(self: *Interp, c: *Call, input: ?*const Value, tail: bool, out: *Value) Error!void {
        if (c.verb == verb_unset) c.verb = if (std.mem.eql(u8, c.name, "where")) verb_where else verbOf(c.name) orelse verb_host;
        // Language-level commands that need unevaluated arguments.
        if (c.verb == verb_where) {
            out.* = try self.cmdWhere(c.*, if (input) |v| v.* else null);
            return;
        }

        // An argument is a list that has been made; what comes down the
        // pipe may still be on its way, for a function of the program's
        // and for the verbs that take it an item at a time.
        const args = try self.valuesRaw(c.args.len);
        for (c.args, args) |a, *slot| {
            // What a function hands to its last call is carried on by
            // the caller: `f ($n - 1) ($acc + [$n])` grows `$acc` there.
            if (tail and a.* == .binop and a.binop.op == .add and a.binop.lhs.* == .var_)
                try self.evalBinopC(&a.binop, true, slot)
            else
                try self.madeInto(a, slot);
        }
        if (self.lookupPtr(c.name)) |v| {
            if (v.* == .func) {
                const f = v.func;
                return if (tail) self.tailTo(f, args, input, out) else self.callInto(f, args, input, null, out);
            }
        }
        out.* = try self.commandCall(c, args, if (input) |v| v.* else null);
    }

    /// A call of something that is not a function of the program's: a
    /// verb of the language, or a command of the host's.
    noinline fn commandCall(self: *Interp, c: *const Call, args: []const Value, input: ?Value) Error!Value {
        const verb = c.verb;
        const in: ?Value = if (input == null or (verb < builtin_sigs.len and takes_items[verb])) input else try self.settle(input.?);
        if (verb >= builtin_sigs.len) return self.hostCall(c, args, in);
        // A builtin is checked against its signature like any command
        // (its answer is its own business).
        try self.checkCall(c.name, &builtin_sigs[verb].sig, args, in);
        if (try self.builtin(verb, args, in)) |v| return v;
        return self.hostCall(c, args, in);
    }

    noinline fn hostCall(self: *Interp, c: *const Call, args: []const Value, input: ?Value) Error!Value {
        // A host command with a signature is checked at the boundary,
        // both ways.
        const sig: ?Signature = if (self.host.signature) |f| f(self.host.ctx, c.name) else null;
        if (sig) |*s| try self.checkCall(c.name, s, args, input);
        if (try self.host.call(self.host.ctx, self, c.name, args, input)) |v| {
            if (sig) |s| {
                if (try self.mismatch(v, s.ret, "answer")) |why| return self.fail("{s}: {s} (the host's slip, not yours)", .{ c.name, why });
            }
            return v;
        }
        return self.fail("unknown command '{s}'", .{c.name});
    }

    /// The arguments and the input against a signature.
    noinline fn checkCall(self: *Interp, name: []const u8, sig: *const Signature, args: []const Value, input: ?Value) Error!void {
        var required: usize = 0;
        for (sig.params) |p| {
            if (!p.optional) required += 1;
        }
        if (args.len < required) {
            // Name what is missing, not what was given.
            var need: std.ArrayList(u8) = .empty;
            for (sig.params[args.len..]) |p| {
                if (p.optional) continue;
                if (need.items.len > 0) try need.append(self.arena, ' ');
                try need.appendSlice(self.arena, p.name);
            }
            return self.fail("{s}: {s} expected", .{ name, need.items });
        }
        if (args.len > sig.params.len and sig.rest == null) {
            return self.fail("{s}: {d} argument(s) at most, got {d}", .{ name, sig.params.len, args.len });
        }
        for (args, 0..) |a, i| {
            if (i < sig.params.len) {
                if (try self.mismatch(a, sig.params[i].shape, sig.params[i].name)) |why| return self.fail("{s}: {s}", .{ name, why });
            } else if (try self.mismatch(a, sig.rest.?, "argument")) |why| return self.fail("{s}: {s}", .{ name, why });
        }
        switch (sig.input) {
            .none => if (input) |v| {
                if (v != .nothing) return self.fail("{s}: takes no input, got a {s}", .{ name, v.typeName() });
            },
            .optional => |s| if (input) |v| {
                if (try self.mismatch(v, s, "input")) |why| return self.fail("{s}: {s}", .{ name, why });
            },
            .required => |s| {
                const v = input orelse return self.fail("{s}: needs input ({s})", .{ name, try s.text(self.arena) });
                if (try self.mismatch(v, s, "input")) |why| return self.fail("{s}: {s}", .{ name, why });
            },
        }
    }

    noinline fn cmdWhere(self: *Interp, c: Call, input: ?Value) Error!Value {
        if (c.args.len != 1) return self.fail("where: one condition expected", .{});
        const cond = c.args[0];
        const in = input orelse return self.fail("where: needs input", .{});
        const saved = self.row;
        defer self.row = saved;
        // `$it` binds in a frame: the running function's, or one for the
        // duration (the session's names stay visible through it).
        const saved_frame = self.frame;
        var temp: ?*Frame = null;
        defer {
            self.frame = saved_frame;
            if (temp) |t| self.releaseFrame(t);
        }
        if (self.frame == null) {
            temp = try self.allocFrame();
            self.frame = temp;
        }
        switch (in) {
            // Over a list still to be made it is one more step of the
            // recipe: the condition becomes a function, run on each
            // item as the item is asked for.
            .seq => {
                self.frame = saved_frame;
                const f = try self.makeClosure("where", &.{}, &.{}, null, cond, true, "");
                return try self.mkSeq(.{ .where = .{ .src = in, .f = f } });
            },
            .table => |t| {
                var rows: std.ArrayList([]const Value) = .empty;
                for (t.rows, 0..) |r, i| {
                    self.row = t.row(i);
                    try self.frame.?.set(self.line, "it", .{ .record = self.row.? });
                    if (try self.test_(cond, "where")) try rows.append(self.arena, r);
                }
                return .{ .table = .{ .cols = t.cols, .rows = rows.items } };
            },
            .list => |l| {
                var keep: std.ArrayList(Value) = .empty;
                for (l) |item| {
                    self.row = if (item == .record) item.record else null;
                    try self.frame.?.set(self.line, "it", item);
                    if (try self.test_(cond, "where")) try keep.append(self.arena, item);
                }
                return .{ .list = keep.items };
            },
            else => return self.fail("where: needs a table or list, got {s}", .{in.typeName()}),
        }
    }

    /// A condition worked out in memory of its own: a yes or no is all
    /// that comes back.
    fn test_(self: *Interp, cond: *Node, what: []const u8) Error!bool {
        const reg = self.enter();
        const v = self.evalNode(cond) catch |e| {
            self.leaveFailed(reg);
            return e;
        };
        const yes = self.condition(v, what) catch |e| {
            self.leaveFailed(reg);
            return e;
        };
        self.leave(reg);
        return yes;
    }

    // ---------------------------------------------------------- sequences
    //
    // A pipeline is pulled from its end. `range`, `map`, `filter`,
    // `take-while`, `skip-while` and `first N` make nothing when they
    // run: each answers a recipe (`Seq`), and whoever wants items
    // (a `reduce`, an `each`, a `for`, a `let`, the prompt showing the
    // answer) walks it, an item at a time, each item in memory of its
    // own that is given back before the next is asked for. So `first 5`
    // after a `map` runs the map five times, and a source of any size
    // is walked in the memory one item takes.

    /// Where a walk has got to: one per recipe in the chain, made where
    /// the walk starts and living as long as it does.
    const Iter = union(enum) {
        list: struct { items: []const Value, i: usize = 0 },
        table: struct { t: Table, i: usize = 0 },
        range: struct { next: i64, hi: ?i64 },
        map: struct { src: *Iter, f: Value },
        filter: struct { src: *Iter, f: Value },
        where: struct { src: *Iter, f: Value },
        take_while: struct { src: *Iter, f: Value, done: bool = false },
        skip_while: struct { src: *Iter, f: Value, skipping: bool = true },
        take: struct { src: *Iter, left: usize },
        chunk: struct { src: *Iter, n: usize },
        /// What has been met is kept in a box of its own: it must
        /// outlast every item, and goes when the walk's caller does.
        uniq: struct {
            src: *Iter,
            box: *Box,
            seen: std.ArrayList(Value) = .empty,
            /// Open addressing over `seen`: a slot holds an item's
            /// place in it plus one, or 0. Kept under half full.
            slots: []u32 = &.{},
            hashes: std.ArrayList(u64) = .empty,
        },
        lines: struct { from: *const Source, arg: Value, off: u64 = 0, data: []u8, pos: usize = 0, len: usize = 0, ended: bool = false },
        items: struct { from: *const Source, arg: Value },
    };
    /// How much of a text is read at a time.
    const piece_len = 16 << 10;

    noinline fn iterOf(self: *Interp, v: Value, cmd: []const u8) Error!*Iter {
        if (v == .seq) switch (v.seq.*) {
            // Every item is needed before the first: made here, where
            // the walk starts, and walked as the list it then is.
            .sort => |q| return self.iterOf(try self.sorted(q.src, q.key, q.desc, null), cmd),
            // Unless only the first few are wanted: then only the
            // best few are ever kept.
            .take => |t| if (t.src == .seq and t.src.seq.* == .sort) {
                const q = t.src.seq.sort;
                return self.iterOf(try self.sorted(q.src, q.key, q.desc, t.n), cmd);
            },
            else => {},
        };
        const it = try self.arena.create(Iter);
        it.* = switch (v) {
            .list => |l| .{ .list = .{ .items = l } },
            .table => |t| .{ .table = .{ .t = t } },
            .seq => |q| switch (q.*) {
                .range => |r| .{ .range = .{ .next = r.lo, .hi = r.hi } },
                .map => |st| .{ .map = .{ .src = try self.iterOf(st.src, cmd), .f = st.f } },
                .filter => |st| .{ .filter = .{ .src = try self.iterOf(st.src, cmd), .f = st.f } },
                .where => |st| .{ .where = .{ .src = try self.iterOf(st.src, cmd), .f = st.f } },
                .take_while => |st| .{ .take_while = .{ .src = try self.iterOf(st.src, cmd), .f = st.f } },
                .skip_while => |st| .{ .skip_while = .{ .src = try self.iterOf(st.src, cmd), .f = st.f } },
                .take => |t| .{ .take = .{ .src = try self.iterOf(t.src, cmd), .left = t.n } },
                .chunk => |t| .{ .chunk = .{ .src = try self.iterOf(t.src, cmd), .n = t.n } },
                .uniq => |t| .{ .uniq = .{ .src = try self.iterOf(t.src, cmd), .box = try self.scratchBox() } },
                .sort => unreachable, // made above
                .lines => |l| .{ .lines = .{ .from = l.from, .arg = l.arg, .data = try self.arena.alloc(u8, piece_len) } },
                .items => |l| .{ .items = .{ .from = l.from, .arg = l.arg } },
            },
            else => return self.fail("{s}: needs a list or table, got a {s}", .{ cmd, v.typeName() }),
        };
        return it;
    }

    /// The next item, or null at the end. What it makes is made in
    /// whatever memory is current: the caller's, for this one item.
    fn pull(self: *Interp, it: *Iter) Error!?Value {
        var v: Value = undefined;
        return if (try self.pullInto(it, &v)) v else null;
    }

    /// The next item, written to `out`; false at the end. The steps a
    /// long pipeline spends its time in are here, and write the item
    /// where it is wanted; the rest are `pullRest`.
    noinline fn pullInto(self: *Interp, it: *Iter, out: *Value) Error!bool {
        switch (it.*) {
            .list => |*l| {
                if (l.i == l.items.len) return false;
                l.i += 1;
                out.* = l.items[l.i - 1];
                return true;
            },
            .range => |*r| {
                if (r.hi) |hi| {
                    if (r.next >= hi) return false;
                }
                // A range without end is stopped from outside.
                try self.poll();
                const n = r.next;
                r.next = std.math.add(i64, n, 1) catch return self.fail(int_too_big, .{});
                out.* = .{ .int = n };
                return true;
            },
            .map => |*m| {
                var item: [1]Value = undefined;
                if (!try self.pullInto(m.src, &item[0])) return false;
                if (m.f != .func) return self.fail("cannot call a {s}", .{m.f.typeName()});
                try self.callInto(m.f.func, &item, null, null, out);
                if (out.* == .seq or out.* == .result) try self.settleAt(out);
                return true;
            },
            .filter => |*f| return self.pullPassing(f.src, &f.f, "filter", out),
            .where => |*f| return self.pullPassing(f.src, &f.f, "where", out),
            .take => |*t| {
                if (t.left == 0) return false;
                t.left -= 1;
                return self.pullInto(t.src, out);
            },
            else => {
                out.* = (try self.pullRest(it)) orelse return false;
                return true;
            },
        }
    }

    noinline fn pullRest(self: *Interp, it: *Iter) Error!?Value {
        switch (it.*) {
            .list, .range, .map, .filter, .where, .take => unreachable,
            .table => |*t| {
                if (t.i == t.t.rows.len) return null;
                t.i += 1;
                return .{ .record = t.t.row(t.i - 1) };
            },
            .take_while => |*t| {
                if (t.done) return null;
                const item = (try self.pull(t.src)) orelse return null;
                if (try self.condition(try self.callValue(t.f, &.{item}, null, null), "take-while")) return item;
                t.done = true;
                return null;
            },
            .skip_while => |*k| {
                if (!k.skipping) return self.pull(k.src);
                k.skipping = false;
                var v: Value = undefined;
                return if (try self.pullPassing(k.src, &k.f, "skip-while", &v)) v else null;
            },
            .uniq => |*u| {
                while (true) {
                    const born = self.box_seq;
                    const reg = self.enter();
                    const item = (self.pull(u.src) catch |e| {
                        self.leaveFailed(reg);
                        return e;
                    }) orelse {
                        self.leave(reg);
                        return null;
                    };
                    // Looked up by what it holds, so an item is found
                    // among any number met before it in a step or two.
                    const h = hashItem(item);
                    var met = false;
                    if (u.slots.len > 0) {
                        var at = h & (u.slots.len - 1);
                        while (u.slots[at] != 0) : (at = (at + 1) & (u.slots.len - 1)) {
                            const i = u.slots[at] - 1;
                            if (u.hashes.items[i] == h and sameRow(u.seen.items[i], item)) {
                                met = true;
                                break;
                            }
                        }
                    }
                    if (met) {
                        _ = try self.leaveKeeping(reg, .nothing, born);
                        continue;
                    }
                    self.uniqKeep(u, item, h) catch |e| {
                        self.leaveFailed(reg);
                        return e;
                    };
                    return try self.leaveKeeping(reg, item, born);
                }
            },
            .chunk => |c| {
                // The last lot is what was left, when that is not N.
                const lot = try self.arena.alloc(Value, c.n);
                var got: usize = 0;
                while (got < c.n) : (got += 1) lot[got] = (try self.pull(c.src)) orelse break;
                if (got == 0) return null;
                return try tableize(self.arena, .{ .list = lot[0..got] });
            },
            .items => |l| {
                try self.poll();
                return l.from.next.?(l.from.ctx, self, l.arg);
            },
            .lines => |*l| {
                // A line that lies across two pieces is gathered here,
                // in the item's own memory; the pieces come and go.
                var line: std.ArrayList(u8) = .empty;
                while (true) {
                    if (l.pos == l.len) {
                        if (l.ended) return if (line.items.len > 0) .{ .str = line.items } else null;
                        l.len = try l.from.read.?(l.from.ctx, self, l.arg, l.off, l.data);
                        l.pos = 0;
                        l.off += l.len;
                        if (l.len == 0) l.ended = true;
                        continue;
                    }
                    const rest = l.data[l.pos..l.len];
                    if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
                        try line.appendSlice(self.arena, rest[0..nl]);
                        l.pos += nl + 1;
                        return .{ .str = line.items };
                    }
                    try line.appendSlice(self.arena, rest);
                    l.pos = l.len;
                }
            },
        }
    }

    /// Remember an item `uniq` has not met before.
    fn uniqKeep(self: *Interp, u: anytype, item: Value, h: u64) Error!void {
        _ = self;
        const a = u.box.arena.allocator();
        if ((u.seen.items.len + 1) * 2 > u.slots.len) {
            const bigger = try a.alloc(u32, @max(16, u.slots.len * 2));
            @memset(bigger, 0);
            for (u.hashes.items, 0..) |old, i| {
                var at = old & (bigger.len - 1);
                while (bigger[at] != 0) at = (at + 1) & (bigger.len - 1);
                bigger[at] = @intCast(i + 1);
            }
            u.slots = bigger;
        }
        try u.seen.append(a, try dupValue(a, item));
        try u.hashes.append(a, h);
        var at = h & (u.slots.len - 1);
        while (u.slots[at] != 0) at = (at + 1) & (u.slots.len - 1);
        u.slots[at] = @intCast(u.seen.items.len);
    }

    /// A box that holds nothing yet, for memory that must outlast the
    /// items of a walk and has no name: nothing holds it, so it goes
    /// when the call or the turn it was made in ends.
    fn scratchBox(self: *Interp) Error!*Box {
        // The box is the heap's, and small. What goes in it is the
        // line's memory, in blocks that come back when the box is
        // freed: a set of what has been met can be as large as a line
        // may be, not as large as the pool that holds a program's
        // named values.
        self.pieces.from = self.line;
        const b = try self.heap.create(Box);
        b.* = .{ .rc = 0, .arena = BoxArena.init(self.pieces.allocator()), .value = .nothing, .born = self.stamp(), .scratch = true };
        b.arena.cap = 64 << 10;
        b.arena.pow2 = true;
        b.dead = true;
        b.next_dead = self.dead;
        self.dead = b;
        return b;
    }

    /// The items of `src` in order: all of them, or with `most` only
    /// the first that many, which is all that is then ever kept (the
    /// lines of a file of any size, `sort | first 10`). `key` is the
    /// column for `sort-by`, or nothing for `sort`.
    noinline fn sorted(self: *Interp, src: Value, key: Value, desc: bool, most: ?usize) Error!Value {
        const cmd: []const u8 = if (key == .str) "sort-by" else "sort";
        const n = most orelse {
            const all = try self.settle(src);
            return if (key == .str) self.sortRows(all, key.str, desc) else self.sortItems(all, desc);
        };
        const best = try self.arena.alloc(Value, n);
        for (best) |*b| b.* = .nothing;
        var have: usize = 0;
        var w = try self.walkOf(src, cmd);
        errdefer w.failed();
        var lp = self.loopBegin();
        while (try w.next()) |item| {
            const k = try self.sortKey(item, key, cmd);
            if (have > 0) {
                const k0 = try self.sortKey(best[0], key, cmd);
                if (try self.orderOf(k0, k, cmd) == null) return self.fail("{s}: {s} a {s} and a {s}, which have no order", .{ cmd, if (key == .str) "the column holds" else "the list holds", k0.typeName(), k.typeName() });
            } else if (try self.orderOf(k, k, cmd) == null) return self.fail("{s}: a {s} has no order", .{ cmd, k.typeName() });
            // Where it goes among the best so far: after its equals,
            // so items that compare the same stay in the order met.
            var at = have;
            while (at > 0) : (at -= 1) {
                const c = (try self.orderOf(try self.sortKey(best[at - 1], key, cmd), k, cmd)).?;
                if (if (desc) c != .lt else c != .gt) break;
            }
            if (at == n) continue;
            const kept = try w.out(item);
            if (have < n) have += 1;
            var i = have - 1;
            while (i > at) : (i -= 1) best[i] = best[i - 1];
            best[at] = kept;
            const home = lp.home orelse continue;
            if (self.stacks[home].since(lp.mark) <= lp.limit) continue;
            try self.compact(home, lp.mark, best);
            lp.limit = 2 * self.stacks[home].since(lp.mark) + compact_slack;
        }
        return tableize(self.arena, .{ .list = best[0..have] });
    }

    /// What an item is ordered by: itself, or its field for `sort-by`.
    fn sortKey(self: *Interp, item: Value, key: Value, cmd: []const u8) Error!Value {
        if (key != .str) {
            if (item == .record) return self.fail("sort: records have no order of their own; sort-by COLUMN sorts them by a field", .{});
            return item;
        }
        if (item != .record) return self.fail("{s}: input is a list whose items are not records of one shape", .{cmd});
        return item.record.get(key.str) orelse self.fail("{s}: no column '{s}'", .{ cmd, key.str });
    }

    /// Two values' order, as `compareValues` has it, and exact numbers
    /// (with each other and with ints) worked out: right, or the line
    /// fails saying it cannot tell. A float and an exact number fail.
    fn orderOf(self: *Interp, a: Value, b: Value, cmd: []const u8) Error!?std.math.Order {
        if (a != .exact and b != .exact) return compareValues(a, b);
        if (!((a == .exact or a == .int or a == .float) and (b == .exact or b == .int or b == .float))) return null;
        if (a == .float or b == .float) return self.fail("{s}: {s}", .{ cmd, float_not_exact });
        var sc = self.exactScratch();
        defer sc.deinit();
        return try self.exactOrder(sc.allocator(), a, b, cmd);
    }

    /// A sort's comparison, which may fail (an exact number's): the
    /// first failure is kept and the sort's answer is not used.
    const SortCtx = struct {
        it: *Interp,
        desc: bool,
        cmd: []const u8,
        ci: usize = 0,
        err: ?Error = null,

        fn less(c: *SortCtx, a: Value, b: Value) bool {
            if (c.err != null) return false;
            const o = (c.it.orderOf(a, b, c.cmd) catch |e| {
                c.err = e;
                return false;
            }) orelse .eq;
            return if (c.desc) o == .gt else o == .lt;
        }
    };

    noinline fn sortItems(self: *Interp, v: Value, desc: bool) Error!Value {
        // A plain list in its values' own order. A table's rows
        // have none of their own: that is `sort-by COLUMN`.
        if (v == .table) return self.fail("sort: a table is sorted by a column: sort-by COLUMN", .{});
        const items = try self.arena.dupe(Value, v.list);
        for (items) |item| {
            if (item == .record) return self.fail("sort: records have no order of their own; sort-by COLUMN sorts them by a field", .{});
            if (try self.orderOf(items[0], item, "sort") == null) {
                return self.fail("sort: the list holds a {s} and a {s}, which have no order", .{ items[0].typeName(), item.typeName() });
            }
        }
        var ctx: SortCtx = .{ .it = self, .desc = desc, .cmd = "sort" };
        std.mem.sort(Value, items, &ctx, struct {
            fn lessThan(c: *SortCtx, a: Value, b: Value) bool {
                return c.less(a, b);
            }
        }.lessThan);
        if (ctx.err) |e| return e;
        return .{ .list = items };
    }

    noinline fn sortRows(self: *Interp, input: Value, key: []const u8, desc: bool) Error!Value {
        // A list of like records written out (`[{ a: 1 }, { a: 2 }]`)
        // fits the table shape and is not yet a table: made one here.
        // It was taken for one as it stood, and the shell died of it
        // (found writing the language's documentation, 2026-12-08).
        const v = try tableize(self.arena, input);
        if (v != .table) return self.fail("sort-by: input is a list whose items are not records of one shape", .{});
        const ci = v.table.col(key) orelse return self.fail("sort-by: no column '{s}'", .{key});
        const rows = try self.arena.dupe([]const Value, v.table.rows);
        // Values with no order between them (a number and a word)
        // cannot be sorted; they were left as they came, in silence.
        for (rows) |row| {
            if (try self.orderOf(rows[0][ci], row[ci], "sort-by") == null) {
                return self.fail("sort-by: column '{s}' holds a {s} and a {s}, which have no order", .{ key, rows[0][ci].typeName(), row[ci].typeName() });
            }
        }
        var ctx: SortCtx = .{ .it = self, .desc = desc, .cmd = "sort-by", .ci = ci };
        std.mem.sort([]const Value, rows, &ctx, struct {
            fn lessThan(c: *SortCtx, a: []const Value, b: []const Value) bool {
                return c.less(a[c.ci], b[c.ci]);
            }
        }.lessThan);
        if (ctx.err) |e| return e;
        return .{ .table = .{ .cols = v.table.cols, .rows = rows } };
    }

    /// The next item of `src` that the function passes (for
    /// `skip-while`, the first it does not). An item that does not
    /// pass is given back before the next is asked for: a filter that
    /// turns away ten thousand in a row holds one.
    noinline fn pullPassing(self: *Interp, src: *Iter, f: *const Value, what: []const u8, out: *Value) Error!bool {
        const skipping = what[0] == 's';
        const where = what[0] == 'w';
        if (f.* != .func) return self.fail("cannot call a {s}", .{f.typeName()});
        var item: [1]Value = undefined;
        var said: Value = undefined;
        while (true) {
            const born = self.box_seq;
            const reg = self.enter();
            const more = self.pullInto(src, &item[0]) catch |e| {
                self.leaveFailed(reg);
                return e;
            };
            if (!more) {
                self.leave(reg);
                return false;
            }
            if (where) self.call_row = if (item[0] == .record) item[0].record else null;
            const yes = self.passes(f.func, &item, what, &said) catch |e| {
                self.leaveFailed(reg);
                return e;
            };
            if (yes != skipping) {
                out.* = item[0];
                try self.leaveKeepingAt(reg, out, born);
                return true;
            }
            said = .nothing;
            try self.leaveKeepingAt(reg, &said, born);
        }
    }

    fn passes(self: *Interp, f: *const Closure, item: *const [1]Value, what: []const u8, said: *Value) Error!bool {
        try self.callInto(f, item, null, null, said);
        if (said.* == .seq or said.* == .result) try self.settleAt(said);
        return switch (said.*) {
            .bool => |b| b,
            else => self.fail("{s}: condition is a {s}, not a bool", .{ what, said.typeName() }),
        };
    }

    /// A walk over a list, a table's rows or a recipe, an item at a
    /// time. For a recipe each item has memory of its own, given back
    /// when the next is asked for (`next`), unless the item, or
    /// something made from it, is kept (`out`).
    const Walk = struct {
        it: *Interp,
        iter: *Iter,
        lazy: bool,
        reg: ?Region = null,
        /// The boxes made for this item (a block written inside the
        /// one that made it, a handle it opened) go with it.
        born: u64 = 0,

        fn next(w: *Walk) Error!?Value {
            var v: Value = undefined;
            return if (try w.nextInto(&v)) v else null;
        }

        /// The next item, written to `out`; false at the end.
        fn nextInto(w: *Walk, item: *Value) Error!bool {
            w.end();
            w.born = w.it.box_seq;
            if (w.lazy) w.reg = w.it.enter();
            const more = w.it.pullInto(w.iter, item) catch |e| {
                w.failed();
                return e;
            };
            if (!more) w.end();
            return more;
        }

        /// Nothing of this item is wanted.
        fn end(w: *Walk) void {
            const r = w.reg orelse return;
            w.reg = null;
            var none: Value = .nothing;
            w.it.leaveKeepingAt(r, &none, w.born) catch {};
        }

        /// An error is on its way out through this item's memory.
        fn failed(w: *Walk) void {
            if (w.reg) |r| w.it.leaveFailed(r);
            w.reg = null;
        }

        /// `v` is wanted after this item's memory is gone.
        fn out(w: *Walk, v: Value) Error!Value {
            var kept = v;
            try w.outAt(&kept);
            return kept;
        }

        /// The same, for a value where it is.
        fn outAt(w: *Walk, v: *Value) Error!void {
            const r = w.reg orelse return;
            w.reg = null;
            return w.it.leaveKeepingAt(r, v, w.born);
        }
    };

    fn walkOf(self: *Interp, v: Value, cmd: []const u8) Error!Walk {
        return .{ .it = self, .iter = try self.iterOf(v, cmd), .lazy = v == .seq };
    }

    /// A list that is still a recipe is made: every item worked out,
    /// in order. Anything else is itself. This is what `let`, a
    /// literal, an argument, a calculation and the prompt do to what
    /// they are given, and what `eager` is for in a pipeline.
    pub noinline fn settle(self: *Interp, v: Value) Error!Value {
        // A result that holds one (`ok` of a file's lines) holds the
        // list once it is kept; `?` takes it out as it is.
        if (v == .result and v.result.val == .seq) return self.mkResult(v.result.ok, try self.settle(v.result.val));
        if (v != .seq) return v;
        // The list is gathered in a buffer of the store's, which takes
        // back each size the buffer has been, and copied once to where
        // it is wanted: gathered in place, every size it had been was
        // left there, and a list cost three times what it holds.
        self.lumps.from = self.line;
        const gather = self.lumps.allocator();
        var items: std.ArrayList(Value) = .empty;
        defer items.deinit(gather);
        var w = try self.walkOf(v, "list");
        errdefer w.failed();
        while (try w.next()) |item| {
            if (items.items.len == self.limits.list_items) {
                return self.fail("a list of more than {d} items was asked for whole (this host's limit; `limits` shows and changes it)", .{self.limits.list_items});
            }
            // Out of the item's memory first: `self.arena` is that
            // memory until it is.
            const kept = try w.out(item);
            try items.append(gather, kept);
        }
        return tableize(self.arena, .{ .list = try self.arena.dupe(Value, items.items) });
    }

    fn made(self: *Interp, n: *Node) Error!Value {
        return self.settle(try self.evalNode(n));
    }

    /// The lines of a text the host reads a piece at a time, as a list
    /// still to be made: what a host command answers for a file too
    /// large to hold.
    pub fn linesOf(self: *Interp, from: *const Source, arg: Value) Error!Value {
        return self.mkSeq(.{ .lines = .{ .from = from, .arg = arg } });
    }

    /// What a host hands over an item at a time, as a list still to
    /// be made: a connection's lines.
    pub fn itemsFrom(self: *Interp, from: *const Source, arg: Value) Error!Value {
        return self.mkSeq(.{ .items = .{ .from = from, .arg = arg } });
    }

    fn mkSeq(self: *Interp, q: Seq) Error!Value {
        const out = try self.arena.create(Seq);
        out.* = q;
        return .{ .seq = out };
    }

    // ----------------------------------------------------------- builtins

    /// Items of a list, or the rows of a table as records.
    fn itemsOf(self: *Interp, v: Value, cmd: []const u8) Error![]const Value {
        return switch (v) {
            .list => |l| l,
            .table => |t| blk: {
                const rs = try self.arena.alloc(Value, t.rows.len);
                for (rs, 0..) |*r, i| r.* = .{ .record = t.row(i) };
                break :blk rs;
            },
            else => self.fail("{s}: needs a list or table, got a {s}", .{ cmd, v.typeName() }),
        };
    }

    /// `bits WIDTHS`: bytes, or one int, as the fields of those widths,
    /// the first field from the top bit down.
    noinline fn splitBits(self: *Interp, v: Value, widths: []const Value, total: usize) Error!Value {
        const out = try self.arena.alloc(Value, widths.len);
        if (v == .int) {
            // One int is a run of exactly as many bits as the widths ask.
            if (total > 63) return self.fail("bits: the widths come to {d} bits; one int gives 63 at most (give bytes for more)", .{total});
            if (v.int < 0 or (v.int >> @intCast(total)) != 0) return self.fail("bits: {d} does not fit in the {d} bits the widths come to", .{ v.int, total });
            var left = total;
            for (widths, out) |w, *o| {
                const width: usize = @intCast(w.int);
                left -= width;
                o.* = .{ .int = (v.int >> @intCast(left)) & ((@as(i64, 1) << @intCast(width)) - 1) };
            }
            return .{ .list = out };
        }
        const n: usize = if (v == .bytes) v.bytes.len else v.list.len;
        if (total != n * 8) return self.fail("bits: the widths come to {d} bits and there are {d} ({d} bytes)", .{ total, n * 8, n });
        var at: usize = 0;
        for (widths, out) |w, *o| {
            var field: i64 = 0;
            var k: usize = 0;
            while (k < @as(usize, @intCast(w.int))) : ({
                k += 1;
                at += 1;
            }) {
                const byte: i64 = if (v == .bytes) v.bytes[at / 8] else blk: {
                    const x = v.list[at / 8].int;
                    if (x < 0 or x > 255) return self.fail("bits: item {d} is {d}; a byte is 0 to 255", .{ at / 8, x });
                    break :blk x;
                };
                field = (field << 1) | ((byte >> @intCast(7 - at % 8)) & 1);
            }
            o.* = .{ .int = field };
        }
        return .{ .list = out };
    }

    /// The pure builtins. null = not one of ours.
    ///
    /// The verbs are worked out in nine functions and not one. As one,
    /// it kept room on the stack for every verb at once, thirteen
    /// kilobytes of it, and a function that calls itself through a
    /// verb (`$xs | map { walk $it }`) paid that at every level.
    noinline fn builtin(self: *Interp, verb: u8, args: []const Value, input: ?Value) Error!?Value {
        const eql = std.mem.eql;
        const name = builtin_sigs[verb].name;
        // A verb that takes its one value from the pipe or as an
        // argument was given both: `"x" | len 3` measured "x" and said
        // nothing of the 3.
        if (input != null and args.len > 0) {
            const sig = &builtin_sigs[verb].sig;
            if (sig.params.len == 1 and sig.params[0].optional and (eql(u8, sig.params[0].name, "value") or eql(u8, sig.params[0].name, "text"))) {
                return self.fail("{s}: its value comes down the pipe or as an argument, not both", .{name});
            }
        }
        if (try self.verbs1(verb, args, input)) |v| return v;
        if (try self.verbs2(verb, args, input)) |v| return v;
        if (try self.verbs3(verb, args, input)) |v| return v;
        if (try self.verbs4(verb, args, input)) |v| return v;
        if (try self.verbs5(verb, args, input)) |v| return v;
        if (try self.verbs6(verb, args, input)) |v| return v;
        if (try self.verbs7(verb, args, input)) |v| return v;
        if (try self.verbs8(verb, args, input)) |v| return v;
        if (try self.verbs9(verb, args, input)) |v| return v;
        return null;
    }

    noinline fn verbs1(self: *Interp, verb: u8, args: []const Value, input: ?Value) Error!?Value {
        const name = builtin_sigs[verb].name;
        if (verb == vid("echo")) {
            var buf: std.ArrayList(u8) = .empty;
            for (args, 0..) |a, i| {
                if (i > 0) try buf.append(self.arena, ' ');
                try renderInline(a, self.arena, &buf);
            }
            return .{ .str = buf.items };
        }
        if (verb == vid("eager")) return try self.settle(input.?);
        if (verb == vid("chunk")) {
            if (args[0].int < 1) return self.fail("chunk: size is {d}; it is how many items go in each, 1 or more", .{args[0].int});
            return try self.mkSeq(.{ .chunk = .{ .src = input.?, .n = @intCast(args[0].int) } });
        }
        if (verb == vid("bits") or verb == vid("from-bits")) {
            const widths = args[0].list;
            var total: usize = 0;
            for (widths, 0..) |w, i| {
                if (w.int < 1 or w.int > 63) return self.fail("{s}: width {d} is {d}; a field is 1 to 63 bits", .{ name, i, w.int });
                total += @intCast(w.int);
            }
            if (verb == vid("bits")) return try self.splitBits(input.?, widths, total);
            // Fields into bytes, the first field's top bit first.
            const fields = input.?.list;
            if (fields.len != widths.len) return self.fail("from-bits: {d} values for {d} widths", .{ fields.len, widths.len });
            if (total % 8 != 0) return self.fail("from-bits: the widths come to {d} bits, which is not a whole number of bytes", .{total});
            const out = try self.arena.alloc(Value, total / 8);
            for (out) |*o| o.* = .{ .int = 0 };
            var at: usize = 0;
            for (fields, widths, 0..) |f, w, i| {
                const width: usize = @intCast(w.int);
                if (f.int < 0 or (f.int >> @intCast(width)) != 0) return self.fail("from-bits: value {d} is {d}, which does not fit in {d} bits", .{ i, f.int, width });
                var bit = width;
                while (bit > 0) : (at += 1) {
                    bit -= 1;
                    if ((f.int >> @intCast(bit)) & 1 == 1) out[at / 8].int |= @as(i64, 0x80) >> @intCast(at % 8);
                }
            }
            return .{ .list = out };
        }
        if (verb == vid("to-ints")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("to-ints: needs input", .{}));
            const out = try self.arena.alloc(Value, v.bytes.len);
            for (v.bytes, out) |b, *o| o.* = .{ .int = b };
            return .{ .list = out };
        }
        if (verb == vid("each")) {
            // For what the function does: every item, in order, and
            // no answer. Nothing is kept, so a source of any size is
            // walked in the memory one item takes.
            var w = try self.walkOf(input.?, "each");
            errdefer w.failed();
            while (try w.next()) |item| _ = try self.callValue(args[0], &.{item}, null, null);
            return .nothing;
        }
        return null;
    }

    noinline fn verbs2(self: *Interp, verb: u8, args: []const Value, input: ?Value) Error!?Value {
        const name = builtin_sigs[verb].name;
        if (input != null and input.? == .seq and verb == vid("len")) {
            var n: i64 = 0;
            var w = try self.walkOf(input.?, "len");
            errdefer w.failed();
            while (try w.next()) |_| n += 1;
            return .{ .int = n };
        }
        if (input != null and input.? == .seq and verb == vid("first")) {
            if (args.len > 0) {
                if (args[0].int < 0) return self.fail("first: count is {d}; it is how many to take, 0 or more", .{args[0].int});
                return try self.mkSeq(.{ .take = .{ .src = input.?, .n = @intCast(args[0].int) } });
            }
            var w = try self.walkOf(if (input.?.seq.* == .sort) try self.mkSeq(.{ .take = .{ .src = input.?, .n = 1 } }) else input.?, "first");
            errdefer w.failed();
            const item = (try w.next()) orelse return .nothing;
            return try w.out(item);
        }
        if (input != null and input.? == .seq and verb == vid("last")) {
            // Walked to its end with only the last few kept: what is
            // let go as a newer item takes its place is squeezed out.
            if (args.len > 0 and args[0].int < 0) return self.fail("last: count is {d}; it is how many to take, 0 or more", .{args[0].int});
            const n: usize = if (args.len > 0) @intCast(args[0].int) else 1;
            const ring = try self.arena.alloc(Value, n);
            for (ring) |*r| r.* = .nothing;
            var seen: usize = 0;
            var w = try self.walkOf(input.?, "last");
            errdefer w.failed();
            var lp = self.loopBegin();
            while (try w.next()) |item| : (seen += 1) {
                if (n == 0) continue;
                ring[seen % n] = try w.out(item);
                const home = lp.home orelse continue;
                if (self.stacks[home].since(lp.mark) <= lp.limit) continue;
                try self.compact(home, lp.mark, ring);
                lp.limit = 2 * self.stacks[home].since(lp.mark) + compact_slack;
            }
            const have = @min(seen, n);
            if (args.len == 0) return if (have == 0) .nothing else ring[(seen - 1) % n];
            const out = try self.arena.alloc(Value, have);
            for (out, 0..) |*o, i| o.* = ring[(seen - have + i) % n];
            return try tableize(self.arena, .{ .list = out });
        }
        if (verb == vid("len")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("len: needs input", .{}));
            return .{ .int = @intCast(switch (v) {
                .str => |s| std.unicode.utf8CountCodepoints(s) catch s.len,
                .bytes => |b| b.len,
                .list => |l| l.len,
                .table => |t| t.rows.len,
                .record => |r| r.keys.len,
                else => return self.fail("len: cannot measure a {s}", .{v.typeName()}),
            }) };
        }
        if (verb == vid("first") or verb == vid("last")) {
            const v = input.?;
            if (args.len > 0 and args[0].int < 0) return self.fail("{s}: count is {d}; it is how many to take, 0 or more", .{ name, args[0].int });
            const n: usize = if (args.len > 0) @intCast(args[0].int) else 1;
            const total = switch (v) {
                .list => |l| l.len,
                .table => |t| t.rows.len,
                else => unreachable,
            };
            // With no count the answer is the item itself, and nothing
            // when there is none. It was a list of one, which looked
            // like the item when shown and was not one when used, and
            // an empty list for an empty one (the user, 2026-12-08:
            // "definitely not great"). With a count it is a list.
            if (args.len == 0) {
                if (total == 0) return .nothing;
                const at = if (verb == vid("first")) 0 else total - 1;
                return switch (v) {
                    .list => |l| l[at],
                    .table => |t| .{ .record = t.row(at) },
                    else => unreachable,
                };
            }
            const k = @min(n, total);
            const lo = if (verb == vid("first")) 0 else total - k;
            return switch (v) {
                .list => |l| .{ .list = l[lo .. lo + k] },
                .table => |t| .{ .table = .{ .cols = t.cols, .rows = t.rows[lo .. lo + k] } },
                else => unreachable,
            };
        }
        return null;
    }

    noinline fn verbs3(self: *Interp, verb: u8, args: []const Value, input: ?Value) Error!?Value {
        const eql = std.mem.eql;
        if (verb == vid("reverse")) {
            const v = input.?;
            switch (v) {
                .list => |l| {
                    const out = try self.arena.dupe(Value, l);
                    std.mem.reverse(Value, out);
                    return .{ .list = out };
                },
                .table => |t| {
                    const out = try self.arena.dupe([]const Value, t.rows);
                    std.mem.reverse([]const Value, out);
                    return .{ .table = .{ .cols = t.cols, .rows = out } };
                },
                else => unreachable,
            }
        }
        if (verb == vid("sort")) {
            if (input.? == .seq) return try self.mkSeq(.{ .sort = .{ .src = input.?, .key = .nothing, .desc = args.len > 0 } });
            return try self.sortItems(input.?, args.len > 0);
        }
        // Each item once, where it first stood: a step of the recipe
        // whatever it is given, so a list, a table and a list still to
        // be made agree on what "the same" is.
        if (verb == vid("uniq")) return try self.mkSeq(.{ .uniq = .{ .src = input.? } });
        if (verb == vid("group-by")) {
            // The rows that share a column's value, together: a row for
            // each value in the order it was first met, with how many
            // rows have it and the rows themselves.
            const v = try tableize(self.arena, input.?);
            if (v != .table) return self.fail("group-by: input is a list whose items are not records of one shape", .{});
            const key = args[0].str;
            if (eql(u8, key, "count") or eql(u8, key, "rows")) return self.fail("group-by: a column called '{s}' would be hidden by the answer's own `{s}`", .{ key, key });
            const ci = v.table.col(key) orelse return self.fail("group-by: no column '{s}'", .{key});
            const Group = struct { key: Value, rows: std.ArrayList([]const Value) };
            var groups: std.ArrayList(Group) = .empty;
            next: for (v.table.rows) |row| {
                for (groups.items) |*g| {
                    if (sameItem(g.key, row[ci])) {
                        try g.rows.append(self.arena, row);
                        continue :next;
                    }
                }
                var g = Group{ .key = row[ci], .rows = .empty };
                try g.rows.append(self.arena, row);
                try groups.append(self.arena, g);
            }
            const cols = try self.arena.dupe([]const u8, &.{ key, "count", "rows" });
            const rows = try self.arena.alloc([]const Value, groups.items.len);
            for (groups.items, 0..) |g, i| {
                rows[i] = try self.arena.dupe(Value, &.{
                    g.key,
                    .{ .int = @intCast(g.rows.items.len) },
                    .{ .table = .{ .cols = v.table.cols, .rows = g.rows.items } },
                });
            }
            return .{ .table = .{ .cols = cols, .rows = rows } };
        }
        if (verb == vid("sort-by")) {
            if (input.? == .seq) return try self.mkSeq(.{ .sort = .{ .src = input.?, .key = args[0], .desc = args.len > 1 } });
            return try self.sortRows(input.?, args[0].str, args.len > 1);
        }
        return null;
    }

    noinline fn verbs4(self: *Interp, verb: u8, args: []const Value, input: ?Value) Error!?Value {
        if (verb == vid("select")) {
            const v = try tableize(self.arena, input.?);
            if (v == .list) return self.fail("select: input is a list whose items are not records of one shape", .{});
            switch (v) {
                .table => |t| {
                    const idx = try self.arena.alloc(usize, args.len);
                    const cols = try self.arena.alloc([]const u8, args.len);
                    for (args, 0..) |a, i| {
                        const cn = a.str;
                        idx[i] = t.col(cn) orelse return self.fail("select: no column '{s}'", .{cn});
                        cols[i] = cn;
                    }
                    const rows = try self.arena.alloc([]const Value, t.rows.len);
                    for (t.rows, 0..) |r, ri| {
                        const nr = try self.arena.alloc(Value, idx.len);
                        for (idx, 0..) |ci, k| nr[k] = r[ci];
                        rows[ri] = nr;
                    }
                    return .{ .table = .{ .cols = cols, .rows = rows } };
                },
                .record => |r| {
                    const keys = try self.arena.alloc([]const u8, args.len);
                    const vals = try self.arena.alloc(Value, args.len);
                    for (args, 0..) |a, i| {
                        const kn = a.str;
                        keys[i] = kn;
                        vals[i] = r.get(kn) orelse return self.fail("select: no field '{s}'", .{kn});
                    }
                    return .{ .record = .{ .keys = keys, .vals = vals } };
                },
                else => unreachable,
            }
        }
        if (verb == vid("get")) {
            // A column of a list of like records, as of a table.
            const from = input.?;
            const whole = if (from == .list and std.fmt.parseInt(usize, args[0].str, 10) == error.InvalidCharacter) try tableize(self.arena, from) else from;
            return try self.fieldOf(whole, args[0].str);
        }
        if (verb == vid("merge")) {
            // A record with the changes laid over the input: the input's
            // keys keep their order, a changed key keeps its place with the
            // new value, a new key goes on the end. What a state update in
            // a view/update program writes instead of every field again.
            const base = input.?.record;
            const over = args[0].record;
            var extra: usize = 0;
            for (over.keys) |k| if (base.get(k) == null) {
                extra += 1;
            };
            const keys = try self.arena.alloc([]const u8, base.keys.len + extra);
            const vals = try self.arena.alloc(Value, base.keys.len + extra);
            for (base.keys, 0..) |k, i| {
                keys[i] = k;
                vals[i] = over.get(k) orelse base.vals[i];
            }
            var n = base.keys.len;
            for (over.keys, 0..) |k, i| if (base.get(k) == null) {
                keys[n] = k;
                vals[n] = over.vals[i];
                n += 1;
            };
            return .{ .record = .{ .keys = keys, .vals = vals } };
        }
        if (verb == vid("keys")) {
            const names = switch (try tableize(self.arena, input.?)) {
                .record => |r| r.keys,
                .table => |t| t.cols,
                else => return self.fail("keys: input is a list whose items are not records of one shape", .{}),
            };
            const vals = try self.arena.alloc(Value, names.len);
            for (names, 0..) |k, i| vals[i] = .{ .str = k };
            return .{ .list = vals };
        }
        return null;
    }

    noinline fn verbs5(self: *Interp, verb: u8, args: []const Value, input: ?Value) Error!?Value {
        const name = builtin_sigs[verb].name;
        if (verb == vid("to-data")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("to-data: needs input", .{}));
            if (!v.isData()) return self.fail("to-data: a {s} is not data (functions, results, handles and bytes never are)", .{v.typeName()});
            var buf: std.ArrayList(u8) = .empty;
            try writeData(v, self.arena, &buf);
            return .{ .str = buf.items };
        }
        if (verb == vid("to-json")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("to-json: needs input", .{}));
            if (!v.isData()) return self.fail("to-json: a {s} is not data (functions, results, handles and bytes never are)", .{v.typeName()});
            var buf: std.ArrayList(u8) = .empty;
            json.encode(v, self.arena, &buf) catch |e| switch (e) {
                // `isData` has passed it: what JSON cannot hold is an
                // exact number (a reader would take any number for a
                // double).
                Error.Runtime => return self.fail("to-json: JSON has no exact numbers; write one as text first (str, or exact-write)", .{}),
                else => return e,
            };
            return .{ .str = buf.items };
        }
        if (verb == vid("from-json")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("from-json: needs input", .{}));
            const text: []const u8 = switch (v) {
                .str => |t| t,
                .bytes => |b| b,
                else => return self.fail("from-json: needs text or bytes", .{}),
            };
            const parsed = json.decode(self.arena, text) catch |e| return switch (e) {
                error.OutOfMemory => Error.OutOfMemory,
                error.Utf8 => self.fail("from-json: a string that is not valid UTF-8", .{}),
                error.BadJson => self.fail("from-json: not JSON", .{}),
            };
            return try tableize(self.arena, parsed);
        }
        if (verb == vid("from-data")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("from-data: needs input", .{}));
            if (v != .str) return self.fail("from-data: needs text", .{});
            // Text that is not data is this command's failure, which a
            // `try` around it catches: not a syntax error in the line
            // that asked.
            const parsed = self.parseData(v.str) catch |e| switch (e) {
                Error.Syntax => return self.fail("from-data: {s}", .{self.err_msg}),
                else => return e,
            };
            return try tableize(self.arena, parsed);
        }
        if (verb == vid("lines")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("lines: needs input", .{}));
            var out: std.ArrayList(Value) = .empty;
            var itl = std.mem.splitScalar(u8, v.str, '\n');
            while (itl.next()) |line| {
                if (line.len > 0) try out.append(self.arena, .{ .str = line });
            }
            return .{ .list = out.items };
        }
        // Results.
        if (verb == vid("ok") or verb == vid("err")) {
            if (args.len > 1) return self.fail("{s}: one value expected", .{name});
            return try self.mkResult(verb == vid("ok"), if (args.len == 1) args[0] else (input orelse .nothing));
        }
        return null;
    }

    noinline fn verbs6(self: *Interp, verb: u8, args: []const Value, input: ?Value) Error!?Value {
        // Higher-order verbs: the function is called with each item (a
        // block argument sees it as `$it`).
        if (verb == vid("map")) return try self.mkSeq(.{ .map = .{ .src = input.?, .f = args[0] } });
        if (verb == vid("filter")) return try self.mkSeq(.{ .filter = .{ .src = input.?, .f = args[0] } });
        // The items before the first for which the function is not
        // true, or the ones from it on. This is how a pipeline stops
        // early: the language has no `break`.
        if (verb == vid("take-while")) return try self.mkSeq(.{ .take_while = .{ .src = input.?, .f = args[0] } });
        if (verb == vid("skip-while")) return try self.mkSeq(.{ .skip_while = .{ .src = input.?, .f = args[0] } });
        if (verb == vid("collect")) {
            // A list of results as one result: `ok` with every value, or
            // the first `err`. It is how many things that can each fail
            // are asked for as a whole: `($xs | map { int $it } | collect)?`.
            const items = try self.itemsOf(input.?, "collect");
            const vals = try self.arena.alloc(Value, items.len);
            for (items, 0..) |item, i| {
                if (item != .result) return self.fail("collect: item {d} is a {s}, not a result", .{ i, item.typeName() });
                if (!item.result.ok) return item;
                vals[i] = item.result.val;
            }
            return try self.mkResult(true, try tableize(self.arena, .{ .list = vals }));
        }
        if (verb == vid("reduce")) {
            // What is carried from item to item is replaced each time:
            // the ones left behind are squeezed out as a loop's are.
            var acc = [1]Value{args[0]};
            if (args[1] != .func) return self.fail("cannot call a {s}", .{args[1].typeName()});
            var w = try self.walkOf(input.?, "reduce");
            var lp = self.loopBegin();
            errdefer w.failed();
            // What the function is given: what is carried, and the item.
            var pair: [2]Value = undefined;
            while (try w.nextInto(&pair[1])) {
                // The function's answer is what is carried, and it runs
                // in this item's own memory, so that a list it adds to
                // is one step from where it is kept.
                self.carry_call = true;
                self.flat_call = w.reg != null;
                pair[0] = acc[0];
                try self.callInto(args[1].func, &pair, null, &.{ "acc", "it" }, &acc[0]);
                if (acc[0] == .seq or acc[0] == .result) try self.settleAt(&acc[0]);
                try w.outAt(&acc[0]);
                const home = lp.home orelse continue;
                if (self.stacks[home].since(lp.mark) <= lp.limit) continue;
                try self.compact(home, lp.mark, &acc);
                lp.limit = 2 * self.stacks[home].since(lp.mark) + compact_slack;
            }
            return acc[0];
        }
        return null;
    }

    noinline fn verbs7(self: *Interp, verb: u8, args: []const Value, input: ?Value) Error!?Value {
        const name = builtin_sigs[verb].name;
        if (verb == vid("any") or verb == vid("all")) {
            const want_any = verb == vid("any");
            var w = try self.walkOf(input.?, name);
            errdefer w.failed();
            while (try w.next()) |item| {
                const hit = try self.condition(try self.callValue(args[0], &.{item}, null, null), name);
                if (want_any == hit) {
                    w.end();
                    return .{ .bool = want_any };
                }
            }
            return .{ .bool = !want_any };
        }
        if (verb == vid("find")) {
            var w = try self.walkOf(input.?, "find");
            errdefer w.failed();
            while (try w.next()) |item| {
                if (try self.condition(try self.callValue(args[0], &.{item}, null, null), "find")) return try w.out(item);
            }
            return .nothing;
        }
        if (verb == vid("range")) {
            const lo = args[0].int;
            if (args.len == 1) return try self.mkSeq(.{ .range = .{ .lo = lo, .hi = null } });
            const hi = args[1].int;
            if (hi < lo) return self.fail("range: from {d} to {d} is backwards", .{ lo, hi });
            return try self.mkSeq(.{ .range = .{ .lo = lo, .hi = hi } });
        }
        // Strings and bytes.
        if (verb == vid("join")) {
            // The text is all that is kept: the items come and go.
            const sep = if (args.len > 0) args[0].str else "";
            var buf: std.ArrayList(u8) = .empty;
            var w = try self.walkOf(input.?, "join");
            errdefer w.failed();
            var i: usize = 0;
            while (try w.next()) |item| : (i += 1) {
                if (item != .str) return self.fail("join: item {d} is a {s}, not a string", .{ i, item.typeName() });
                // The item's memory is current: the text grows in the
                // caller's, which is what was current before the walk.
                const home = if (w.reg) |r| r.parent else self.arena;
                if (i > 0) try buf.appendSlice(home, sep);
                try buf.appendSlice(home, item.str);
            }
            return .{ .str = buf.items };
        }
        if (verb == vid("split")) {
            const v = input.?;
            const sep = if (args.len > 0) args[0].str else " ";
            if (sep.len == 0) return self.fail("split: empty separator", .{});
            var out: std.ArrayList(Value) = .empty;
            var its = std.mem.splitSequence(u8, v.str, sep);
            while (its.next()) |part| try out.append(self.arena, .{ .str = part });
            return .{ .list = out.items };
        }
        return null;
    }

    noinline fn verbs8(self: *Interp, verb: u8, args: []const Value, input: ?Value) Error!?Value {
        const name = builtin_sigs[verb].name;
        if (verb == vid("str")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("str: needs input", .{}));
            if (v == .exact) {
                var sc = self.exactScratch();
                defer sc.deinit();
                const w = exactWritten(sc.allocator(), v.exact, exact_figures) catch |e| return self.exactFail("str", e);
                return .{ .str = try rawDupe(self.arena, u8, w.text) };
            }
            var buf: std.ArrayList(u8) = .empty;
            try renderInline(v, self.arena, &buf);
            return .{ .str = buf.items };
        }
        if (verb == vid("int")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("int: needs input", .{}));
            if (v == .exact) return try self.exactConvert("int", v.exact);
            return switch (v) {
                .int => try self.mkResult(true, v),
                .float => |f| if (std.math.isFinite(f) and f > -9.3e18 and f < 9.3e18)
                    try self.mkResult(true, .{ .int = @intFromFloat(@trunc(f)) })
                else
                    try self.mkResult(false, .{ .str = try std.fmt.allocPrint(self.arena, "not an int: {s}", .{try floatText(self.arena, f)}) }),
                .str => |s| if (std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\r\n"), 10)) |i|
                    try self.mkResult(true, .{ .int = i })
                else |_|
                    try self.mkResult(false, .{ .str = try std.fmt.allocPrint(self.arena, "not a number: {s}", .{s}) }),
                else => unreachable,
            };
        }
        if (verb == vid("float")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("float: needs input", .{}));
            if (v == .exact) return try self.exactConvert("float", v.exact);
            return switch (v) {
                .float => try self.mkResult(true, v),
                .int => |i| try self.mkResult(true, .{ .float = @floatFromInt(i) }),
                .str => |s| if (std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t\r\n"))) |f|
                    try self.mkResult(true, .{ .float = f })
                else |_|
                    try self.mkResult(false, .{ .str = try std.fmt.allocPrint(self.arena, "not a number: {s}", .{s}) }),
                else => unreachable,
            };
        }
        if (verb == vid("round") or verb == vid("floor") or verb == vid("ceil")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("{s}: needs input", .{name}));
            return switch (v) {
                .int => v,
                .exact => |x| try self.exactConvert(name, x),
                .float => |f| .{ .float = if (verb == vid("round")) @round(f) else if (verb == vid("floor")) @floor(f) else @ceil(f) },
                else => unreachable,
            };
        }
        if (verb == vid("type")) {
            const v = input orelse (if (args.len > 0) args[0] else .nothing);
            return .{ .str = v.typeName() };
        }
        return null;
    }

    noinline fn verbs9(self: *Interp, verb: u8, args: []const Value, input: ?Value) Error!?Value {
        // Shapes at a boundary: `x | check $Shape` is `ok x`, or an err
        // saying what does not fit.
        if (verb == vid("check")) {
            if (args.len == 0 or args[args.len - 1] != .shape) return self.fail("check: a shape expected (last)", .{});
            const s = args[args.len - 1].shape.*;
            const v = input orelse (if (args.len == 2) args[0] else return self.fail("check: needs input, or a value before the shape", .{}));
            if (try self.mismatch(v, s, "it")) |why| return try self.mkResult(false, .{ .str = why });
            return try self.mkResult(true, v);
        }
        // `signature NAME`: a host command's signature as a record (its
        // shapes as shape values), or nothing.
        if (verb == vid("signature")) {
            const hosted: ?Signature = if (self.host.signature) |f| f(self.host.ctx, args[0].str) else null;
            const sig = hosted orelse builtinSignature(args[0].str) orelse return .nothing;
            return try self.signatureRecord(args[0].str, sig);
        }
        if (verb == vid("to-bytes")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("to-bytes: needs input", .{}));
            return switch (v) {
                .str => |s| .{ .bytes = s },
                .bytes => v,
                // A list of ints is the bytes with those values.
                .list => |l| blk: {
                    const out = try self.arena.alloc(u8, l.len);
                    for (l, out, 0..) |x, *o, i| {
                        if (x.int < 0 or x.int > 255) return self.fail("to-bytes: item {d} is {d}; a byte is 0 to 255", .{ i, x.int });
                        o.* = @intCast(x.int);
                    }
                    break :blk .{ .bytes = out };
                },
                else => unreachable,
            };
        }
        if (verb == vid("from-bytes")) {
            const v = input orelse (if (args.len > 0) args[0] else return self.fail("from-bytes: needs input", .{}));
            if (!std.unicode.utf8ValidateSlice(v.bytes)) return try self.mkResult(false, .{ .str = "not valid UTF-8" });
            return try self.mkResult(true, .{ .str = v.bytes });
        }
        if (verb == vid("use")) return try self.cmdUse(args);
        return null;
    }

    /// `use path` or `use name`: the module's text — the host's `module`
    /// command finds it (a bare name in a store, a path in the view; a
    /// host without one answers `open`) — evaluated in a scope of its
    /// own; its bindings come back as a record. Functions in it keep the
    /// scope alive and call each other by name.
    noinline fn cmdUse(self: *Interp, args: []const Value) Error!Value {
        const path = args[0].str;
        if (self.use_depth == max_use_depth) return self.fail("use: modules nested too deep at {s}", .{path});
        var answer = try self.host.call(self.host.ctx, self, "module", args, null);
        if (answer == null) answer = try self.host.call(self.host.ctx, self, "open", args, null);
        var text = answer orelse return self.fail("use: cannot read {s}", .{path});
        if (text == .result) {
            if (!text.result.ok) {
                var why: std.ArrayList(u8) = .empty;
                try renderInline(text.result.val, self.arena, &why);
                return self.fail("use: {s}: {s}", .{ path, why.items });
            }
            text = text.result.val;
        }
        if (text != .str) return self.fail("use: {s} is not text", .{path});
        const mod = try self.newScope();
        const saved_scope = self.scope;
        const saved_frame = self.frame;
        self.scope = mod;
        self.frame = null;
        self.use_depth += 1;
        defer {
            self.scope = saved_scope;
            self.frame = saved_frame;
            self.use_depth -= 1;
            mod.held = false;
        }
        _ = try self.evalSource(text.str);
        const keys = try self.arena.alloc([]const u8, mod.names.items.len);
        const vals = try self.arena.alloc(Value, mod.names.items.len);
        for (mod.names.items, mod.slots.items, 0..) |n, slot, i| {
            keys[i] = try self.arena.dupe(u8, n);
            vals[i] = try dupValue(self.arena, slot.value);
        }
        return .{ .record = .{ .keys = keys, .vals = vals } };
    }

    // ------------------------------------------------------------- shapes

    /// A shape with every `$name` looked up: what `shape …` evaluates to,
    /// so a shape value carries no names to resolve later.
    noinline fn resolveShape(self: *Interp, s: Shape) Error!Shape {
        switch (s) {
            .ref => |name| {
                const v = self.lookup(name) orelse return self.fail("shape: unknown variable ${s}", .{name});
                if (v != .shape) return self.fail("shape: ${s} is a {s}, not a shape", .{ name, v.typeName() });
                return v.shape.*;
            },
            .list_of, .ok, .err => |inner| {
                const out = try self.arena.create(Shape);
                out.* = try self.resolveShape(inner.*);
                return switch (s) {
                    .list_of => .{ .list_of = out },
                    .ok => .{ .ok = out },
                    else => .{ .err = out },
                };
            },
            .record_of => |fields| {
                const out = try self.arena.alloc(Shape.Field, fields.len);
                for (fields, 0..) |f, i| out[i] = .{ .key = f.key, .shape = try self.resolveShape(f.shape) };
                return .{ .record_of = out };
            },
            .one_of => |alts| {
                const out = try self.arena.alloc(Shape, alts.len);
                for (alts, 0..) |alt, i| out[i] = try self.resolveShape(alt);
                return .{ .one_of = out };
            },
            else => return s,
        }
    }

    /// Null when `v` has shape `s`; else why not — "path is 3, not
    /// string", "path.size is a string, not int", "path has no field
    /// 'size'" — with `path` naming what was checked.
    pub noinline fn mismatch(self: *Interp, v: Value, s: Shape, path: []const u8) Error!?[]const u8 {
        const fits: bool = switch (s) {
            .any => true,
            .nothing => v == .nothing,
            .bool => v == .bool,
            .int => v == .int,
            .float => v == .float,
            .exact => v == .exact,
            .string => v == .str,
            .bytes => v == .bytes,
            .list => v == .list or v == .table or v == .seq,
            .record => v == .record,
            .table => v == .table or v == .seq or (v == .list and for (v.list) |x| {
                if (x != .record) break false;
            } else true),
            .function => v == .func,
            .result => v == .result,
            .shape => v == .shape,
            .handle => v == .handle,
            .kind => |k| v == .handle and std.mem.eql(u8, v.handle.kind, k),
            .word => |w| v == .str and std.mem.eql(u8, v.str, w),
            .ref => return self.mismatch(v, try self.resolveShape(s), path),
            .one_of => |alts| for (alts) |alt| {
                if (try self.mismatch(v, alt, path) == null) break true;
            } else false,
            .list_of => |inner| {
                const items: []const Value = switch (v) {
                    .list => |l| l,
                    .table => |t| blk: {
                        const rs = try self.arena.alloc(Value, t.rows.len);
                        for (rs, 0..) |*r, i| r.* = .{ .record = t.row(i) };
                        break :blk rs;
                    },
                    // Its items are not made yet, and are not made to
                    // be looked at: they are checked where they are used.
                    .seq => return null,
                    else => return try self.explain(v, s, path),
                };
                for (items, 0..) |item, i| {
                    if (try self.mismatch(item, inner.*, try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ path, i }))) |why| return why;
                }
                return null;
            },
            .record_of => |fields| {
                if (v != .record) return try self.explain(v, s, path);
                for (fields) |f| {
                    const fv = v.record.get(f.key) orelse return try std.fmt.allocPrint(self.arena, "{s} has no field '{s}'", .{ path, f.key });
                    if (try self.mismatch(fv, f.shape, try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ path, f.key }))) |why| return why;
                }
                return null;
            },
            .ok, .err => |inner| {
                if (v != .result or v.result.ok != (s == .ok)) return try self.explain(v, s, path);
                return self.mismatch(v.result.val, inner.*, try std.fmt.allocPrint(self.arena, "{s} ({s})", .{ path, if (s == .ok) "ok" else "err" }));
            },
        };
        if (fits) return null;
        return try self.explain(v, s, path);
    }

    noinline fn explain(self: *Interp, v: Value, s: Shape, path: []const u8) Error![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(self.arena, path);
        try buf.appendSlice(self.arena, " is ");
        switch (v) {
            .nothing, .bool, .int, .float => try renderInline(v, self.arena, &buf),
            .str => |t| if (t.len <= 24) {
                try writeStr(t, self.arena, &buf);
            } else try buf.appendSlice(self.arena, "a string"),
            .result => |r| {
                try buf.appendSlice(self.arena, if (r.ok) "ok " else "err ");
                if (r.val == .record or r.val == .table or r.val == .list) {
                    try buf.appendSlice(self.arena, "a ");
                    try buf.appendSlice(self.arena, r.val.typeName());
                } else try renderInline(r.val, self.arena, &buf);
            },
            else => {
                try buf.appendSlice(self.arena, "a ");
                try buf.appendSlice(self.arena, v.typeName());
            },
        }
        try buf.appendSlice(self.arena, ", not ");
        try s.write(self.arena, &buf);
        return buf.items;
    }

    /// The part of `s` that no pattern in `pats` covers, or null when
    /// they cover it all. A catch-all covers anything; a word needs a
    /// literal; `bool` both literals; `ok S` an `ok p` whose `p` covers
    /// S; a record shape a record pattern whose fields all cover theirs;
    /// a list shape `[..]`; everything else a catch-all.
    noinline fn uncovered(self: *Interp, s: Shape, pats: []const *const Pattern) Error!?Shape {
        for (pats) |p| if (p.irrefutable()) return null;
        switch (s) {
            .one_of => |alts| {
                for (alts) |alt| if (try self.uncovered(alt, pats)) |u| return u;
                return null;
            },
            .ref => return self.uncovered(try self.resolveShape(s), pats),
            .word => |w| {
                for (pats) |p| if (p.* == .lit and p.lit == .str and std.mem.eql(u8, p.lit.str, w)) return null;
                return s;
            },
            .nothing => {
                for (pats) |p| if (p.* == .lit and p.lit == .nothing) return null;
                return s;
            },
            .bool => {
                var t = false;
                var f = false;
                for (pats) |p| if (p.* == .lit and p.lit == .bool) {
                    if (p.lit.bool) t = true else f = true;
                };
                if (t and f) return null;
                return .{ .word = if (t) "false" else "true" };
            },
            .result => {
                const any: Shape = .any;
                const both = [_]Shape{ .{ .ok = &any }, .{ .err = &any } };
                return self.uncovered(.{ .one_of = &both }, pats);
            },
            .ok, .err => |inner| {
                var subs: std.ArrayList(*const Pattern) = .empty;
                for (pats) |p| {
                    if (p.* == .ok and s == .ok) try subs.append(self.arena, p.ok);
                    if (p.* == .err and s == .err) try subs.append(self.arena, p.err);
                }
                const u = (try self.uncovered(inner.*, subs.items)) orelse return null;
                const boxed = try self.arena.create(Shape);
                boxed.* = u;
                return if (s == .ok) .{ .ok = boxed } else .{ .err = boxed };
            },
            .record_of => |fields| {
                var recs: std.ArrayList(*const Pattern) = .empty;
                for (pats) |p| if (p.* == .record) try recs.append(self.arena, p);
                return if (try self.recordCovered(fields, recs.items)) null else s;
            },
            .list_of => {
                for (pats) |p| if (p.* == .list and p.list.items.len == 0 and p.list.has_rest) return null;
                return s;
            },
            else => return s,
        }
    }

    /// Do these record patterns, together, match every record of the
    /// shape? Case by case: take the first field any pattern names,
    /// split the field's shape into its alternatives, and for each keep
    /// the patterns that admit it — with that field crossed off — until
    /// a pattern has nothing left to ask (it matches) or no pattern
    /// remains for some case (it does not).
    fn recordCovered(self: *Interp, fields: []const Shape.Field, pats: []const *const Pattern) Error!bool {
        var key: ?[]const u8 = null;
        for (pats) |p| {
            if (p.record.len == 0) return true;
            if (key == null) key = p.record[0].key;
        }
        const k = key orelse return false;
        const fshape = for (fields) |f| {
            if (std.mem.eql(u8, f.key, k)) break f.shape;
        } else return false; // a field the shape does not promise: never relied on
        const cases: []const Shape = switch (fshape) {
            .one_of => |alts| alts,
            .bool => &.{ .{ .word = "true" }, .{ .word = "false" } },
            else => &.{fshape},
        };
        for (cases) |case| {
            var kept: std.ArrayList(*const Pattern) = .empty;
            for (pats) |p| {
                var admits = true;
                var rest: std.ArrayList(FieldPat) = .empty;
                for (p.record) |fp| {
                    if (!std.mem.eql(u8, fp.key, k)) {
                        try rest.append(self.arena, fp);
                        continue;
                    }
                    if (fp.pat) |*sub| {
                        const one = [_]*const Pattern{sub};
                        const probe: Shape = if (fshape == .bool and case == .word) .bool else case;
                        if (fshape == .bool) {
                            // The bool cases are words here; a literal must name this one.
                            admits = sub.irrefutable() or (sub.* == .lit and sub.lit == .bool and sub.lit.bool == std.mem.eql(u8, case.word, "true"));
                        } else admits = (try self.uncovered(probe, &one)) == null;
                    }
                }
                if (!admits) continue;
                const np = try self.arena.create(Pattern);
                np.* = .{ .record = rest.items };
                try kept.append(self.arena, np);
            }
            if (!try self.recordCovered(fields, kept.items)) return false;
        }
        return true;
    }

    noinline fn signatureRecord(self: *Interp, name: []const u8, sig: Signature) Error!Value {
        const a = self.arena;
        const params = try a.alloc(Value, sig.params.len);
        for (sig.params, 0..) |p, i| {
            const sh = try a.create(Shape);
            sh.* = p.shape;
            const keys = try a.dupe([]const u8, &.{ "name", "shape", "optional" });
            const vals = try a.dupe(Value, &.{ .{ .str = p.name }, .{ .shape = sh }, .{ .bool = p.optional } });
            params[i] = .{ .record = .{ .keys = keys, .vals = vals } };
        }
        const rest: Value = if (sig.rest) |r| blk: {
            const sh = try a.create(Shape);
            sh.* = r;
            break :blk .{ .shape = sh };
        } else .nothing;
        const input: Value = switch (sig.input) {
            .none => .nothing,
            .optional, .required => |s| blk: {
                const sh = try a.create(Shape);
                sh.* = s;
                break :blk .{ .shape = sh };
            },
        };
        const ret = try a.create(Shape);
        ret.* = sig.ret;
        const keys = try a.dupe([]const u8, &.{ "name", "params", "rest", "input", "returns" });
        const vals = try a.dupe(Value, &.{ .{ .str = name }, try tableize(a, .{ .list = params }), rest, input, .{ .shape = ret } });
        return .{ .record = .{ .keys = keys, .vals = vals } };
    }
};

/// A float as text that reads back as a float: a fraction always
/// (`3.0`, never `3`), exponent form for the very large and small.
pub fn floatText(a: std.mem.Allocator, f: f64) Error![]const u8 {
    if (std.math.isNan(f)) return "nan";
    if (std.math.isInf(f)) return if (f > 0) "inf" else "-inf";
    const mag = @abs(f);
    var buf: [64]u8 = undefined;
    if (mag != 0 and (mag >= 1e15 or mag < 1e-4)) return a.dupe(u8, std.fmt.bufPrint(&buf, "{e}", .{f}) catch "0.0");
    const t = std.fmt.bufPrint(&buf, "{d}", .{f}) catch "0.0";
    if (std.mem.indexOfScalar(u8, t, '.') == null) return std.mem.concat(a, u8, &.{ t, ".0" });
    return a.dupe(u8, t);
}

/// Deep copy of a shape (annotations outlive the line arena).
fn dupShape(a: std.mem.Allocator, s: Shape) Error!Shape {
    return switch (s) {
        .kind => |k| .{ .kind = try a.dupe(u8, k) },
        .word => |w| .{ .word = try a.dupe(u8, w) },
        .ref => |r| .{ .ref = try a.dupe(u8, r) },
        .list_of => |inner| .{ .list_of = try dupShapePtr(a, inner) },
        .ok => |inner| .{ .ok = try dupShapePtr(a, inner) },
        .err => |inner| .{ .err = try dupShapePtr(a, inner) },
        .record_of => |fields| blk: {
            const out = try a.alloc(Shape.Field, fields.len);
            for (fields, 0..) |f, i| out[i] = .{ .key = try a.dupe(u8, f.key), .shape = try dupShape(a, f.shape) };
            break :blk .{ .record_of = out };
        },
        .one_of => |alts| blk: {
            const out = try a.alloc(Shape, alts.len);
            for (alts, 0..) |alt, i| out[i] = try dupShape(a, alt);
            break :blk .{ .one_of = out };
        },
        else => s,
    };
}

fn dupShapePtr(a: std.mem.Allocator, s: *const Shape) Error!*const Shape {
    const out = try a.create(Shape);
    out.* = try dupShape(a, s.*);
    return out;
}

/// A list of records with one shape is a table; anything else is itself.
/// The data syntax has no table literal — a table IS a list of records —
/// so readers call this on what they parse.
pub fn tableize(a: std.mem.Allocator, v: Value) Error!Value {
    if (v != .list or v.list.len == 0) return v;
    const first = v.list[0];
    if (first != .record) return v;
    const cols = first.record.keys;
    for (v.list) |item| {
        if (item != .record or item.record.keys.len != cols.len) return v;
        for (item.record.keys, cols) |k, c| {
            if (!std.mem.eql(u8, k, c)) return v;
        }
    }
    const rows = try a.alloc([]const Value, v.list.len);
    for (v.list, 0..) |item, i| rows[i] = item.record.vals;
    return .{ .table = .{ .cols = cols, .rows = rows } };
}

/// Write a value as a data literal the strict parser reads back: the
/// interchange form for files (`to-data` / `from-data`) and for programs
/// that hand msh structured results. Functions, results and bytes are
/// not data (Error.Runtime; `to-data` says so first).
pub fn writeData(v: Value, a: std.mem.Allocator, out: *std.ArrayList(u8)) Error!void {
    switch (v) {
        .nothing => try out.appendSlice(a, "null"),
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .int => |i| {
            var buf: [24]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&buf, "{d}", .{i}) catch "0");
        },
        .float => |f| {
            if (!std.math.isFinite(f)) return Error.Runtime;
            try out.appendSlice(a, try floatText(a, f));
        },
        .str => |s| try writeStr(s, a, out),
        // The sum that makes it, which `literal` reads back (and which,
        // as code, makes it too): `(exact "1/3")`.
        .exact => |x| {
            const text = exactSource(a, x) catch |e| return if (e == error.OutOfMemory) Error.OutOfMemory else Error.Runtime;
            try out.appendSlice(a, "(exact ");
            try writeStr(text, a, out);
            try out.append(a, ')');
        },
        .list => |l| {
            try out.append(a, '[');
            for (l, 0..) |item, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try writeData(item, a, out);
            }
            try out.append(a, ']');
        },
        .record => |r| {
            try out.append(a, '{');
            for (r.keys, r.vals, 0..) |k, val, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try out.appendSlice(a, k);
                try out.appendSlice(a, ": ");
                try writeData(val, a, out);
            }
            try out.append(a, '}');
        },
        .table => |t| {
            try out.append(a, '[');
            for (t.rows, 0..) |row, ri| {
                if (ri > 0) try out.appendSlice(a, ",\n ");
                try writeData(.{ .record = .{ .keys = t.cols, .vals = row } }, a, out);
            }
            try out.append(a, ']');
        },
        .bytes, .func, .result, .handle, .shape, .seq => return Error.Runtime,
    }
}

/// Quote unless the text reads back as the same bare word.
fn writeStr(s: []const u8, a: std.mem.Allocator, out: *std.ArrayList(u8)) Error!void {
    var bare = s.len > 0 and !std.ascii.isDigit(s[0]) and s[0] != '-' and s[0] != '$';
    for (s) |c| {
        if (!Lexer.isWordChar(c) or c == ':' or c == '#') bare = false;
    }
    if (bare and s[s.len - 1] == ':') bare = false;
    for ([_][]const u8{ "true", "false", "null", "nothing", "not", "and", "or", "in", "fn", "match", "try", "shape", "_", "bit-and", "bit-or", "bit-xor", "bit-not", "shift-left", "shift-right" }) |kw| {
        if (std.mem.eql(u8, s, kw)) bare = false;
    }
    if (bare) return out.appendSlice(a, s);
    try out.append(a, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '$' => try out.appendSlice(a, "\\$"),
        else => try out.append(a, c),
    };
    try out.append(a, '"');
}

/// Deep copy of a tree (function bodies outlive the line arena).
fn dupNode(a: std.mem.Allocator, n: *Node) Error!*Node {
    const out = try a.create(Node);
    out.* = switch (n.*) {
        .let => |l| .{ .let = .{ .name = try a.dupe(u8, l.name), .shape = if (l.shape) |s| try dupShape(a, s) else null, .expr = try dupNode(a, l.expr) } },
        .def => |d| .{ .def = .{ .name = try a.dupe(u8, d.name), .params = try dupStrs(a, d.params), .param_shapes = try dupShapes(a, d.param_shapes), .ret = if (d.ret) |r| try dupShape(a, r) else null, .body = try dupNode(a, d.body), .src = try a.dupe(u8, d.src) } },
        .if_ => |c| .{ .if_ = .{ .cond = try dupNode(a, c.cond), .then = try dupNode(a, c.then), .else_ = if (c.else_) |e| try dupNode(a, e) else null } },
        .for_ => |f| .{ .for_ = .{ .name = try a.dupe(u8, f.name), .iter = try dupNode(a, f.iter), .body = try dupNode(a, f.body) } },
        .while_ => |w| .{ .while_ = .{ .cond = try dupNode(a, w.cond), .body = try dupNode(a, w.body) } },
        .block => |stmts| .{ .block = try dupNodes(a, stmts) },
        .pipeline => |p| .{ .pipeline = .{ .stages = try dupNodes(a, p.stages), .redirect = if (p.redirect) |r| try a.dupe(u8, r) else null } },
        .call => |c| .{ .call = .{ .name = try a.dupe(u8, c.name), .args = try dupNodes(a, c.args) } },
        .callv => |c| .{ .callv = .{ .callee = try dupNode(a, c.callee), .args = try dupNodes(a, c.args) } },
        .lit => |v| .{ .lit = try dupValue(a, v) },
        .word => |w| .{ .word = try a.dupe(u8, w) },
        .var_ => |v| .{ .var_ = try a.dupe(u8, v) },
        .interp => |parts| blk: {
            const ps = try a.alloc(StrPart, parts.len);
            for (parts, 0..) |p, i| ps[i] = switch (p) {
                .text => |t| .{ .text = try a.dupe(u8, t) },
                .var_ => |v| .{ .var_ = try a.dupe(u8, v) },
            };
            break :blk .{ .interp = ps };
        },
        .field => |f| .{ .field = .{ .base = try dupNode(a, f.base), .name = try a.dupe(u8, f.name) } },
        .list => |items| .{ .list = try dupNodes(a, items) },
        .record => |fields| blk: {
            const fs = try a.alloc(RecField, fields.len);
            for (fields, 0..) |f, i| fs[i] = .{ .key = try a.dupe(u8, f.key), .value = try dupNode(a, f.value) };
            break :blk .{ .record = fs };
        },
        .binop => |b| .{ .binop = .{ .op = b.op, .lhs = try dupNode(a, b.lhs), .rhs = try dupNode(a, b.rhs) } },
        .unop => |u| .{ .unop = .{ .op = u.op, .operand = try dupNode(a, u.operand) } },
        .fn_ => |f| .{ .fn_ = .{ .params = try dupStrs(a, f.params), .param_shapes = try dupShapes(a, f.param_shapes), .ret = if (f.ret) |r| try dupShape(a, r) else null, .body = try dupNode(a, f.body), .implicit = f.implicit, .src = try a.dupe(u8, f.src) } },
        .match_ => |m| blk: {
            const arms = try a.alloc(Arm, m.arms.len);
            for (m.arms, 0..) |arm, i| arms[i] = .{
                .pat = try dupPattern(a, &arm.pat),
                .guard = if (arm.guard) |g| try dupNode(a, g) else null,
                .body = try dupNode(a, arm.body),
            };
            break :blk .{ .match_ = .{ .subject = try dupNode(a, m.subject), .shape = if (m.shape) |s| try dupShape(a, s) else null, .arms = arms } };
        },
        .shape_lit => |s| .{ .shape_lit = try dupShape(a, s) },
        .try_ => |inner| .{ .try_ = try dupNode(a, inner) },
        .unwrap => |inner| .{ .unwrap = try dupNode(a, inner) },
    };
    return out;
}

fn dupShapes(a: std.mem.Allocator, ss: []const ?Shape) Error![]const ?Shape {
    const out = try a.alloc(?Shape, ss.len);
    for (ss, 0..) |s, i| out[i] = if (s) |sh| try dupShape(a, sh) else null;
    return out;
}

fn dupPattern(a: std.mem.Allocator, p: *const Pattern) Error!Pattern {
    return switch (p.*) {
        .wild => .wild,
        .bind => |n| .{ .bind = try a.dupe(u8, n) },
        .lit => |v| .{ .lit = try dupValue(a, v) },
        .ok => |inner| .{ .ok = try dupPatternPtr(a, inner) },
        .err => |inner| .{ .err = try dupPatternPtr(a, inner) },
        .list => |lp| blk: {
            const items = try a.alloc(Pattern, lp.items.len);
            for (lp.items, 0..) |*ip, i| items[i] = try dupPattern(a, ip);
            break :blk .{ .list = .{ .items = items, .has_rest = lp.has_rest, .rest = if (lp.rest) |r| try a.dupe(u8, r) else null } };
        },
        .record => |fps| blk: {
            const out = try a.alloc(FieldPat, fps.len);
            for (fps, 0..) |fp, i| out[i] = .{ .key = try a.dupe(u8, fp.key), .pat = if (fp.pat) |*sub| try dupPattern(a, sub) else null };
            break :blk .{ .record = out };
        },
    };
}

fn dupPatternPtr(a: std.mem.Allocator, p: *const Pattern) Error!*const Pattern {
    const out = try a.create(Pattern);
    out.* = try dupPattern(a, p);
    return out;
}

fn dupNodes(a: std.mem.Allocator, ns: []const *Node) Error![]const *Node {
    const out = try a.alloc(*Node, ns.len);
    for (ns, 0..) |n, i| out[i] = try dupNode(a, n);
    return out;
}

/// Structural equality. Values of different types are never equal
/// (the `==` operator refuses to compare them at all); functions are
/// equal only to themselves.
/// The same item, to `uniq` and `group-by`: equal as `==` has it, so
/// an int and a float of one value are one.
/// Two items `uniq` takes for one: the same value, where a number is
/// the same as another of the same worth (`1` and `1.0`), in an item
/// and in the fields of a row.
fn sameRow(a: Value, b: Value) bool {
    if (a != .record or b != .record) return sameItem(a, b);
    if (a.record.keys.len != b.record.keys.len) return false;
    for (a.record.keys, a.record.vals) |k, v| {
        const o = b.record.get(k) orelse return false;
        if (!sameItem(v, o)) return false;
    }
    return true;
}

/// A number that two items have in common whenever `sameRow` says
/// they are one (and, with luck, seldom otherwise).
fn hashItem(v: Value) u64 {
    const mix = std.hash.Wyhash.hash;
    return switch (v) {
        .nothing => 1,
        .bool => |b| if (b) 2 else 3,
        // By worth: `1` and `1.0` are one item.
        .int, .float => blk: {
            const f = asFloat(v);
            const bits: u64 = @bitCast(if (f == 0) @as(f64, 0) else f);
            break :blk mix(4, std.mem.asBytes(&bits));
        },
        .str => |t| mix(5, t),
        .bytes => |t| mix(6, t),
        // A whole number is one item with the int it equals.
        .exact => |x| if (exactInt(x)) |i| hashItem(.{ .int = i }) else mix(16, x),
        .list => |l| blk: {
            var h: u64 = 7;
            for (l) |x| h = mix(h, std.mem.asBytes(&hashItem(x)));
            break :blk h;
        },
        // Fields in any order are the same record.
        .record => |r| blk: {
            var h: u64 = 8;
            for (r.keys, r.vals) |k, x| h +%= mix(hashItem(x), k);
            break :blk h;
        },
        .table => |t| blk: {
            var h: u64 = 9;
            for (t.rows) |row| {
                for (row) |x| h = mix(h, std.mem.asBytes(&hashItem(x)));
            }
            break :blk h;
        },
        .func => |f| mix(10, std.mem.asBytes(&@intFromPtr(f))),
        .handle => |f| mix(11, std.mem.asBytes(&@intFromPtr(f))),
        .result => |r| mix(if (r.ok) 12 else 13, std.mem.asBytes(&hashItem(r.val))),
        .shape => 14,
        .seq => |q| mix(15, std.mem.asBytes(&@intFromPtr(q))),
    };
}

fn sameItem(a: Value, b: Value) bool {
    const numbers = (a == .int or a == .float) and (b == .int or b == .float);
    if (numbers) return compareValues(a, b) == .eq;
    if (a == .exact and b == .int) return exactInt(a.exact) == b.int;
    if (a == .int and b == .exact) return exactInt(b.exact) == a.int;
    return valueEql(a, b);
}

pub fn valueEql(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .nothing => true,
        .bool => a.bool == b.bool,
        .int => a.int == b.int,
        .float => a.float == b.float,
        .str => std.mem.eql(u8, a.str, b.str),
        .bytes => std.mem.eql(u8, a.bytes, b.bytes),
        // The same bytes are the same value; for a fraction, different
        // bytes are a different one. Two expressions that are equal
        // and kept differently are told apart only by `==`, which
        // works them out (`Interp.exactOrder`).
        .exact => std.mem.eql(u8, a.exact, b.exact),
        .list => blk: {
            if (a.list.len != b.list.len) break :blk false;
            for (a.list, b.list) |x, y| {
                if (!valueEql(x, y)) break :blk false;
            }
            break :blk true;
        },
        .record => blk: {
            if (a.record.keys.len != b.record.keys.len) break :blk false;
            for (a.record.keys, a.record.vals) |k, v| {
                const o = b.record.get(k) orelse break :blk false;
                if (!valueEql(v, o)) break :blk false;
            }
            break :blk true;
        },
        .table => blk: {
            if (a.table.rows.len != b.table.rows.len or a.table.cols.len != b.table.cols.len) break :blk false;
            for (a.table.cols, b.table.cols) |x, y| {
                if (!std.mem.eql(u8, x, y)) break :blk false;
            }
            for (a.table.rows, b.table.rows) |x, y| {
                for (x, y) |p, q| {
                    if (!valueEql(p, q)) break :blk false;
                }
            }
            break :blk true;
        },
        .func => a.func == b.func,
        .handle => a.handle == b.handle,
        .result => a.result.ok == b.result.ok and valueEql(a.result.val, b.result.val),
        .shape => shapeEql(a.shape.*, b.shape.*),
        .seq => a.seq == b.seq, // compared after it is made (`settle`)
    };
}

/// Shapes are equal when they are written the same.
fn shapeEql(a: Shape, b: Shape) bool {
    var bufs: [2][256]u8 = undefined;
    var fa = std.heap.FixedBufferAllocator.init(&bufs[0]);
    var fb = std.heap.FixedBufferAllocator.init(&bufs[1]);
    const ta = a.text(fa.allocator()) catch return false;
    const tb = b.text(fb.allocator()) catch return false;
    return std.mem.eql(u8, ta, tb);
}

/// Ordering, for values of one orderable type only.
pub fn compareValues(a: Value, b: Value) ?std.math.Order {
    if (a == .int and b == .int) return std.math.order(a.int, b.int);
    // The numeric tower: an int orders against a float by value (as
    // f64, so a magnitude past 2^53 loses precision — a shell's bargain).
    if (isNumber(a) and isNumber(b)) {
        const x = asFloat(a);
        const y = asFloat(b);
        return if (x < y) .lt else if (x > y) .gt else .eq;
    }
    if (a == .str and b == .str) return std.mem.order(u8, a.str, b.str);
    if (a == .bytes and b == .bytes) return std.mem.order(u8, a.bytes, b.bytes);
    return null;
}

/// A number in the tower: an int or a float.
fn isNumber(v: Value) bool {
    return v == .int or v == .float;
}

/// A number's value as f64 (for a mixed-kind operation or comparison).
fn asFloat(v: Value) f64 {
    return switch (v) {
        .int => |i| @floatFromInt(i),
        .float => |f| f,
        else => unreachable,
    };
}

// ------------------------------------------------------- exact numbers
//
// An exact number is `calc`'s value kept flat (see `Value.exact`). The
// language does its operators and comparisons (`Interp.exactBinop`,
// `Interp.exactOrder`); the commands that make one and take one apart
// are the host's (user/calccmds.zig), through the `pub` calls here.

/// The figures an exact number is written to by `str`: `calc`'s own.
pub const exact_figures = 40;

/// An exact number's value, its parts made in `a`.
pub fn exactVal(a: std.mem.Allocator, x: []const u8) calc.Error!calc.Val {
    return calc.unflatten(a, x);
}

/// An exact number written in decimal, as `calc` writes it.
pub fn exactWritten(a: std.mem.Allocator, x: []const u8, figures: usize) calc.Error!calc.Written {
    return calc.writeVal(a, try calc.unflatten(a, x), figures);
}

/// The sum that makes an exact number, in the calculator's syntax.
pub fn exactSource(a: std.mem.Allocator, x: []const u8) calc.Error![]const u8 {
    return calc.source(a, try calc.unflatten(a, x));
}

/// The int an exact number is, when it is a whole number that fits.
fn exactInt(x: []const u8) ?i64 {
    return calc.flatInt(x);
}

/// Deep copy into another allocator (values outlive the line arena).
/// Functions are shared, not copied: a function IS its box.
pub fn dupValue(a: std.mem.Allocator, v: Value) Error!Value {
    return switch (v) {
        .nothing, .bool, .int, .float, .func, .handle => v,
        .shape => |s| .{ .shape = try dupShapePtr(a, s) },
        .str => |s| .{ .str = try a.dupe(u8, s) },
        .bytes => |s| .{ .bytes = try a.dupe(u8, s) },
        .exact => |s| .{ .exact = try a.dupe(u8, s) },
        .list => |l| blk: {
            const out = try a.alloc(Value, l.len);
            for (l, 0..) |x, i| out[i] = try dupValue(a, x);
            break :blk .{ .list = out };
        },
        .record => |r| .{ .record = .{ .keys = try dupStrs(a, r.keys), .vals = try dupVals(a, r.vals) } },
        .table => |t| blk: {
            const rows = try a.alloc([]const Value, t.rows.len);
            for (t.rows, 0..) |r, i| rows[i] = try dupVals(a, r);
            break :blk .{ .table = .{ .cols = try dupStrs(a, t.cols), .rows = rows } };
        },
        .result => |r| blk: {
            const out = try a.create(Result);
            out.* = .{ .ok = r.ok, .val = try dupValue(a, r.val) };
            break :blk .{ .result = out };
        },
        .seq => |q| blk: {
            const out = try a.create(Seq);
            const ps = q.parts();
            out.* = q.with(try dupValue(a, ps[0]), try dupValue(a, ps[1]));
            break :blk .{ .seq = out };
        },
    };
}

/// One more reference on every function inside a value.
fn retainValue(v: Value) void {
    switch (v) {
        .func => |cl| cl.box.rc += 1,
        .handle => |h| h.box.rc += 1,
        .list => |l| for (l) |x| retainValue(x),
        .record => |r| for (r.vals) |x| retainValue(x),
        .table => |t| for (t.rows) |row| {
            for (row) |x| retainValue(x);
        },
        .result => |r| retainValue(r.val),
        .seq => |q| for (q.parts()) |x| retainValue(x),
        else => {},
    }
}

fn dupStrs(a: std.mem.Allocator, ss: []const []const u8) Error![]const []const u8 {
    const out = try a.alloc([]const u8, ss.len);
    for (ss, 0..) |s, i| out[i] = try a.dupe(u8, s);
    return out;
}

fn dupVals(a: std.mem.Allocator, vs: []const Value) Error![]const Value {
    const out = try a.alloc(Value, vs.len);
    for (vs, 0..) |v, i| out[i] = try dupValue(a, v);
    return out;
}

// ------------------------------------------------------------- rendering

/// Render a value as the human sees it: scalars plain, lists one per
/// line, records as "key: value" lines, tables as aligned columns.
pub fn render(v: Value, a: std.mem.Allocator, out: *std.ArrayList(u8)) Error!void {
    switch (v) {
        .nothing => {},
        // At the top, an `ok` shows what it holds (the answer is the
        // interesting part; `ls` is a table on the screen, not "ok
        // <table>") and an `err` says so.
        .result => |r| {
            if (r.ok) return render(r.val, a, out);
            try renderInline(v, a, out);
            try out.append(a, '\n');
        },
        .bool, .int, .float, .exact, .str, .bytes, .func, .handle, .shape, .seq => {
            try renderInline(v, a, out);
            try out.append(a, '\n');
        },
        .list => |l| {
            // Records of one shape are shown as the table they are:
            // stacked one above the next, nothing says where one ends.
            if (l.len > 0 and l[0] == .record) {
                const t = try tableize(a, v);
                if (t == .table) return render(t, a, out);
            }
            // One item to a line, whatever it is: a list inside is
            // `[2, 3]` and a record `{a: 1}`. Each was shown in full,
            // so `[1, [2, 3]]` read as three items and two unlike
            // records as one.
            for (l) |item| {
                try renderInline(item, a, out);
                try out.append(a, '\n');
            }
        },
        .record => |r| {
            var w: usize = 0;
            for (r.keys) |k| w = @max(w, k.len);
            for (r.keys, r.vals) |k, val| {
                try out.appendSlice(a, k);
                try out.append(a, ':');
                try out.appendNTimes(a, ' ', w - k.len + 1);
                try renderInline(val, a, out);
                try out.append(a, '\n');
            }
        },
        .table => |t| {
            const widths = try a.alloc(usize, t.cols.len);
            for (t.cols, 0..) |c, i| widths[i] = c.len;
            var cell: std.ArrayList(u8) = .empty;
            for (t.rows) |r| {
                for (r, 0..) |val, i| {
                    cell.clearRetainingCapacity();
                    try renderInline(val, a, &cell);
                    widths[i] = @max(widths[i], @min(cell.items.len, 40));
                }
            }
            try renderRow(a, out, t.cols.len, widths, HeaderCells{ .cols = t.cols }, true);
            for (t.rows) |r| try renderRow(a, out, t.cols.len, widths, RowCells{ .vals = r }, false);
        },
    }
}

const HeaderCells = struct {
    cols: []const []const u8,
    fn cellText(self: @This(), a: std.mem.Allocator, i: usize, buf: *std.ArrayList(u8)) Error!void {
        try buf.appendSlice(a, self.cols[i]);
    }
};

const RowCells = struct {
    vals: []const Value,
    fn cellText(self: @This(), a: std.mem.Allocator, i: usize, buf: *std.ArrayList(u8)) Error!void {
        try renderInline(self.vals[i], a, buf);
    }
};

fn renderRow(a: std.mem.Allocator, out: *std.ArrayList(u8), ncols: usize, widths: []const usize, cells: anytype, header: bool) Error!void {
    var cell: std.ArrayList(u8) = .empty;
    for (0..ncols) |i| {
        cell.clearRetainingCapacity();
        try cells.cellText(a, i, &cell);
        const text = cell.items[0..@min(cell.items.len, 40)];
        try out.appendSlice(a, text);
        if (i + 1 < ncols) try out.appendNTimes(a, ' ', widths[i] - text.len + 2);
    }
    try out.append(a, '\n');
    if (header) {
        for (0..ncols) |i| {
            try out.appendNTimes(a, '-', widths[i]);
            if (i + 1 < ncols) try out.appendNTimes(a, ' ', 2);
        }
        try out.append(a, '\n');
    }
}

/// One-line form (cells, echo, interpolation).
pub fn renderInline(v: Value, a: std.mem.Allocator, out: *std.ArrayList(u8)) Error!void {
    switch (v) {
        .nothing => {},
        .bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .int => |i| {
            var buf: [24]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&buf, "{d}", .{i}) catch "?");
        },
        .float => |f| try out.appendSlice(a, try floatText(a, f)),
        .exact => |x| {
            // What `str` gives; one that cannot be written says so (and
            // `str` fails on it).
            const w = exactWritten(a, x, exact_figures) catch |e| switch (e) {
                error.OutOfMemory => return Error.OutOfMemory,
                else => return out.appendSlice(a, "<exact: cannot be written>"),
            };
            try out.appendSlice(a, w.text);
        },
        .str => |s| try out.appendSlice(a, s),
        .bytes => |b| {
            var buf: [32]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&buf, "<bytes: {d}>", .{b.len}) catch "<bytes>");
        },
        .shape => |s| try s.write(a, out),
        .seq => try out.appendSlice(a, "<list>"), // shown after it is made (`settle`)
        .list => |l| {
            try out.append(a, '[');
            for (l, 0..) |item, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try renderInline(item, a, out);
            }
            try out.append(a, ']');
        },
        .record => |r| {
            try out.append(a, '{');
            for (r.keys, r.vals, 0..) |k, val, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try out.appendSlice(a, k);
                try out.appendSlice(a, ": ");
                try renderInline(val, a, out);
            }
            try out.append(a, '}');
        },
        .table => |t| {
            var buf: [32]u8 = undefined;
            try out.appendSlice(a, std.fmt.bufPrint(&buf, "<table: {d} rows>", .{t.rows.len}) catch "<table>");
        },
        .func => |cl| {
            try out.appendSlice(a, "<fn ");
            try out.appendSlice(a, cl.name);
            if (cl.implicit) {
                try out.appendSlice(a, " { $it }");
            } else {
                try out.appendSlice(a, " [");
                for (cl.params, 0..) |p, i| {
                    if (i > 0) try out.appendSlice(a, ", ");
                    try out.appendSlice(a, p);
                }
                try out.append(a, ']');
            }
            try out.append(a, '>');
        },
        .result => |r| {
            try out.appendSlice(a, if (r.ok) "ok " else "err ");
            try renderInline(r.val, a, out);
        },
        .handle => |h| {
            var buf: [24]u8 = undefined;
            try out.append(a, '<');
            try out.appendSlice(a, h.kind);
            try out.appendSlice(a, std.fmt.bufPrint(&buf, " {d}", .{h.id}) catch "");
            if (h.closed) try out.appendSlice(a, " closed");
            try out.append(a, '>');
        },
    }
}

// ----------------------------------------------------------------- lexer

const Tok = union(enum) {
    word: []const u8,
    string: []const u8, // raw contents, escapes and $vars unprocessed
    number: Value, // an int, or a float
    var_: []const u8,
    ret_arrow, // `->`, the return shape of a function
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    pipe,
    semi,
    newline,
    redirect,
    comma,
    question,
    arrow,
    op: Op,
    /// `-` hard against a `$` or a `(`, with nothing glued before it:
    /// the negative of what follows (`-$a`, `-(1 + 2)`).
    neg,
    /// An operator without the space it needs on each side (`$a*2`,
    /// `$a>2`, `1 +$b`): never an operator and never a word, so the
    /// parser can say what is wrong with it.
    tight: []const u8,
    eof,
};

const Op = enum { eq, ne, lt, le, gt, ge, add, sub, mul, div, mod, @"and", @"or", assign, bit_and, bit_or, bit_xor, shift_left, shift_right };

/// The operators on an int's bits are words, since `|` is the pipe:
/// `$flags bit-and 0x80`. `bit-or` and `bit-xor` bind as `+` does,
/// `bit-and` and the shifts as `*` does.
const bit_words = [_]struct { word: []const u8, op: Op, tight: bool }{
    .{ .word = "bit-and", .op = .bit_and, .tight = true },
    .{ .word = "shift-left", .op = .shift_left, .tight = true },
    .{ .word = "shift-right", .op = .shift_right, .tight = true },
    .{ .word = "bit-or", .op = .bit_or, .tight = false },
    .{ .word = "bit-xor", .op = .bit_xor, .tight = false },
};

fn bitWord(t: Tok, tight: bool) ?Op {
    if (t != .word) return null;
    for (bit_words) |b| {
        if (b.tight == tight and std.mem.eql(u8, t.word, b.word)) return b.op;
    }
    return null;
}

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    /// Set while lexing expression context so '-' before a digit is a
    /// number and '>' is a comparison; at command level '>' redirects.
    expr: bool = false,

    fn isWordChar(c: u8) bool {
        return switch (c) {
            ' ', '\t', '\r', '\n', '(', ')', '[', ']', '{', '}', '|', ';', '"', '$', ',', '>', '<', '=', '!', '?' => false,
            else => true,
        };
    }

    fn peekByte(l: *Lexer) ?u8 {
        return if (l.pos < l.src.len) l.src[l.pos] else null;
    }

    fn isSpace(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\r' or c == '\n';
    }

    /// Is the byte at `at` free of what comes before it: at the start,
    /// after a space, or after something that opens (a bracket, a
    /// comma, a pipe)? A token that is not is glued to a value.
    fn freeBefore(l: *const Lexer, at: usize) bool {
        if (at == 0) return true;
        return switch (l.src[at - 1]) {
            ' ', '\t', '\r', '\n', '(', '[', '{', ',', '|', ';', '=', ':' => true,
            else => false,
        };
    }

    fn spaceAfter(l: *const Lexer) bool {
        return l.pos >= l.src.len or isSpace(l.src[l.pos]);
    }

    /// A comparison is an operator with a space on each side, like the
    /// arithmetic ones; `$a>2` is neither that nor a redirect.
    fn cmp(l: *const Lexer, at: usize, op: Op) Tok {
        if ((at > 0 and !isSpace(l.src[at - 1])) or !l.spaceAfter()) return .{ .tight = l.src[at..l.pos] };
        return .{ .op = op };
    }

    fn next(l: *Lexer) Tok {
        while (l.pos < l.src.len and (l.src[l.pos] == ' ' or l.src[l.pos] == '\t' or l.src[l.pos] == '\r')) l.pos += 1;
        if (l.pos < l.src.len and l.src[l.pos] == '#') {
            while (l.pos < l.src.len and l.src[l.pos] != '\n') l.pos += 1;
        }
        if (l.pos >= l.src.len) return .eof;
        const c = l.src[l.pos];
        const at = l.pos;
        l.pos += 1;
        switch (c) {
            '\n' => return .newline,
            '(' => return .lparen,
            ')' => return .rparen,
            '{' => return .lbrace,
            '}' => return .rbrace,
            '[' => return .lbracket,
            ']' => return .rbracket,
            '|' => return .pipe,
            ';' => return .semi,
            ',' => return .comma,
            '?' => return .question,
            '>' => {
                if (l.peekByte() == '=') {
                    l.pos += 1;
                    return l.cmp(at, .ge);
                }
                return if (l.expr) l.cmp(at, .gt) else .redirect;
            },
            '<' => {
                if (l.peekByte() == '=') {
                    l.pos += 1;
                    return l.cmp(at, .le);
                }
                return l.cmp(at, .lt);
            },
            '=' => {
                if (l.peekByte() == '=') {
                    l.pos += 1;
                    return l.cmp(at, .eq);
                }
                if (l.peekByte() == '>') {
                    l.pos += 1;
                    return .arrow;
                }
                return .{ .op = .assign };
            },
            '!' => {
                if (l.peekByte() == '=') {
                    l.pos += 1;
                    return l.cmp(at, .ne);
                }
                return .{ .word = "!" };
            },
            '"' => return .{ .string = l.stringRest().body },
            '$' => {
                // A name is letters, digits and `_`, and may have a
                // `-` inside it, as a command's and a field's may:
                // `$first-arg`, `$a-2`. A `-` belongs to the name only
                // with a letter or a digit after it, so `$a-$b` and
                // `$a-` end the name at `a`. Subtraction is `$a - 2`.
                const start = l.pos;
                l.pos = nameEnd(l.src, l.pos);
                return .{ .var_ = l.src[start..l.pos] };
            },
            else => {},
        }
        // A word, possibly a number with a size unit.
        const start = l.pos - 1;
        while (l.pos < l.src.len and isWordChar(l.src[l.pos])) l.pos += 1;
        // In expression context, a lone '.' after a word is field access;
        // words themselves may contain dots (paths, versions).
        const w = l.src[start..l.pos];
        if (w.len == 1 and w[0] == '-' and l.peekByte() == '>') {
            l.pos += 1;
            return .ret_arrow;
        }
        const is_op = switch (w[0]) {
            '+', '-', '*', '/', '%' => true,
            else => false,
        };
        // An operator's sign glued to the value before it (`$a*2`,
        // `$a-$b`, `(1)-2`, `$dir/file`) is not arithmetic and not an
        // argument: it was read as a word, and the line did something
        // other than what it looks like.
        if (is_op and !l.freeBefore(start)) {
            l.pos = start + 1;
            return .{ .tight = w[0..1] };
        }
        if (w.len == 1 and w[0] == '-' and (l.peekByte() == '$' or l.peekByte() == '(')) return .neg;
        // Where operators live, one glued to the number after it
        // (`$a *2`, `$a +2`) is the same mistake from the other side. A
        // `-2` there is a negative number, and a `/` may begin a path.
        if (l.expr and w.len > 1 and (w[0] == '+' or w[0] == '*' or w[0] == '%' or (w[0] == '/' and std.ascii.isDigit(w[1])))) {
            if (parseNumber(w[1..]) != null) {
                l.pos = start + 1;
                return .{ .tight = w[0..1] };
            }
        }
        if (parseNumber(w)) |n| return .{ .number = n };
        // A minus sign hard against a number is a negative number, as
        // an argument too: `round -2.5`. It was a word there, since a
        // command's arguments may be flags, and no flag is a number.
        if (w.len > 1 and w[0] == '-') {
            if (parseNumber(w[1..])) |n| return .{ .number = switch (n) {
                .int => |i| .{ .int = -%i },
                .float => |f| .{ .float = -f },
                else => unreachable,
            } };
        }
        if (w.len == 1 and l.expr and is_op and !l.spaceAfter()) return .{ .tight = w };
        if (w.len == 1 and l.expr) switch (w[0]) {
            '+' => return .{ .op = .add },
            '-' => return .{ .op = .sub },
            '*' => return .{ .op = .mul },
            '/' => return .{ .op = .div },
            '%' => return .{ .op = .mod },
            else => {},
        };
        return .{ .word = w };
    }

    /// The rest of a string whose opening quote is behind `pos`: its raw
    /// contents (escapes unprocessed) and whether its closing quote was
    /// found, which `pos` is then past. A string runs across line
    /// breaks, so the highlighter resumes one here at a line's start.
    fn stringRest(l: *Lexer) struct { body: []const u8, closed: bool } {
        const start = l.pos;
        while (l.pos < l.src.len and l.src[l.pos] != '"') : (l.pos += 1) {
            if (l.src[l.pos] == '\\' and l.pos + 1 < l.src.len) l.pos += 1;
        }
        const s = l.src[start..l.pos];
        const closed = l.pos < l.src.len;
        if (closed) l.pos += 1;
        return .{ .body = s, .closed = closed };
    }

    /// Where a variable's name that starts at `from` ends.
    fn nameEnd(src: []const u8, from: usize) usize {
        var i = from;
        while (i < src.len) : (i += 1) {
            const ch = src[i];
            if (std.ascii.isAlphanumeric(ch) or ch == '_') continue;
            if (ch == '-' and i > from and i + 1 < src.len and std.ascii.isAlphanumeric(src[i + 1])) continue;
            break;
        }
        return i;
    }

    /// `42`, `4kb`, `0x2a`; `1.5`, `2e3`, `1.5kb` (a fraction or an
    /// exponent makes a float). Anything else — `1.2.3`, `10.77.0.1` — is a word.
    fn parseNumber(w: []const u8) ?Value {
        if (w.len == 0 or !std.ascii.isDigit(w[0])) return null;
        // `0x7e`: an int written in sixteens, as a device's bytes are.
        if (w.len > 2 and w[0] == '0' and (w[1] == 'x' or w[1] == 'X')) {
            return .{ .int = std.fmt.parseInt(i64, w[2..], 16) catch return null };
        }
        var i: usize = 0;
        while (i < w.len and std.ascii.isDigit(w[i])) i += 1;
        var is_float = false;
        if (i + 1 < w.len and w[i] == '.' and std.ascii.isDigit(w[i + 1])) {
            is_float = true;
            i += 1;
            while (i < w.len and std.ascii.isDigit(w[i])) i += 1;
        }
        if (i < w.len and (w[i] == 'e' or w[i] == 'E')) {
            var j = i + 1;
            if (j < w.len and (w[j] == '+' or w[j] == '-')) j += 1;
            if (j < w.len and std.ascii.isDigit(w[j])) {
                is_float = true;
                i = j;
                while (i < w.len and std.ascii.isDigit(w[i])) i += 1;
            }
        }
        const unit = w[i..];
        const mult: i64 = if (unit.len == 0) 1 else if (std.ascii.eqlIgnoreCase(unit, "b")) 1 else if (std.ascii.eqlIgnoreCase(unit, "kb")) 1024 else if (std.ascii.eqlIgnoreCase(unit, "mb")) 1024 * 1024 else if (std.ascii.eqlIgnoreCase(unit, "gb")) 1024 * 1024 * 1024 else return null;
        if (is_float) {
            const f = std.fmt.parseFloat(f64, w[0..i]) catch return null;
            return .{ .float = f * @as(f64, @floatFromInt(mult)) };
        }
        const v = std.fmt.parseInt(i64, w[0..i], 10) catch return null;
        return .{ .int = std.math.mul(i64, v, mult) catch return null };
    }
};

// ------------------------------------------------------------ highlight

/// What a stretch of msh source is, for an editor to colour it. The
/// interpreter's own `Lexer` decides every boundary: the highlighter only
/// names what it hands back, so a line is coloured the way it is read.
pub const TokenClass = enum(u8) {
    plain, // a bare word, an argument, a path
    comment,
    string, // a string's quotes and text
    interp, // `${` and `}` inside a string
    number,
    keyword, // `let`, `if`, `and`, `true`, ...
    variable, // `$name`, and the name inside `${...}`
    operator, // `|`, `==`, `=>`, `->`, `?`, an operator word standing free
    punct, // brackets, braces, `,` and `;`
    command, // the word a stage starts with, and the name a `def` binds
    key, // a record's `key:`
};

/// One classified stretch of a line, by byte offsets into it. What lies
/// between spans (spaces) is plain. `refused` marks what the lexer
/// already knows the parser will refuse: an operator glued to a value
/// (`$a*2`) and a `${` with no `}` after it in the string.
pub const TokenSpan = struct { start: usize, end: usize, class: TokenClass, refused: bool = false };

/// How a line begins, which is what msh carries across a line break:
/// inside a string a line above opened (a string runs on to its closing
/// quote, as the interpreter reads it) or in code, and how many brackets
/// are open there. `lists` has bit `i` set when the bracket open at
/// level `i` is a `[` (levels past 23 are taken for blocks): a line
/// inside a list starts with an item, not a command. `.code` and
/// `.string` are the two starts at the top level.
pub const LineState = packed struct(u32) {
    in_string: bool = false,
    /// Open brackets, saturating at 127.
    depth: u7 = 0,
    lists: u24 = 0,

    pub const code: LineState = .{};
    pub const string: LineState = .{ .in_string = true };

    /// A line starting here may restart a parse: in code, nothing open.
    pub fn top(s: LineState) bool {
        return !s.in_string and s.depth == 0;
    }

    /// The innermost open bracket is a `[`.
    pub fn inList(s: LineState) bool {
        if (s.depth == 0 or s.depth > 24) return false;
        return (s.lists >> @intCast(s.depth - 1)) & 1 != 0;
    }

    fn open(s: *LineState, list: bool) void {
        if (s.depth == std.math.maxInt(u7)) return;
        if (s.depth < 24) {
            const bit = @as(u24, 1) << @intCast(s.depth);
            if (list) s.lists |= bit else s.lists &= ~bit;
        }
        s.depth += 1;
    }

    fn close(s: *LineState) void {
        s.depth -|= 1;
    }

    fn name(s: LineState) []const u8 {
        return if (s.in_string) "string" else "code";
    }
};

const keywords = [_][]const u8{
    "let",     "def",     "fn",         "if",          "else", "for",  "in",    "while", "match",   "try",     "shape",
    "ok",      "err",     "not",        "and",         "or",   "true", "false", "null",  "nothing", "bit-and", "bit-or",
    "bit-xor", "bit-not", "shift-left", "shift-right",
};

pub fn isKeyword(w: []const u8) bool {
    for (keywords) |k| if (std.mem.eql(u8, w, k)) return true;
    return false;
}

/// The spans of one line of msh source, in order, from the state the line
/// starts in. It never fails: a half-typed string runs to the line's end
/// (and `endState` says the next line starts inside it), a stray brace is
/// punctuation, an operator glued to a value is still an operator.
/// `line` holds no line break.
pub const LineTokens = struct {
    lex: Lexer,
    state: LineState,
    /// The next word is a stage's first: a command.
    command_pos: bool = true,
    /// The last word was `def` (the next names a function) or `let` or
    /// `for` (the next names a variable).
    after: enum { none, def, bind } = .none,
    /// A string's text still to be split around its `${...}`s: from
    /// `str_at` to `str_end`, then `str_close` (its quote) if it has one.
    str_at: usize = 0,
    str_end: usize = 0,
    str_close: bool = false,
    in_str: bool = false,
    queue: [3]TokenSpan = undefined,
    queued: usize = 0,
    taken: usize = 0,

    pub fn init(line: []const u8, start: LineState) LineTokens {
        var t: LineTokens = .{ .lex = .{ .src = line }, .state = start };
        t.state.in_string = false;
        // A line inside a list starts with one of its items.
        t.command_pos = !start.inList();
        if (start.in_string) t.openString(0);
        return t;
    }

    /// Where the next line starts: valid once `next` has returned null.
    pub fn endState(t: *const LineTokens) LineState {
        return t.state;
    }

    /// The rest of a string from `body_start`, its opening quote (if on
    /// this line) already behind.
    fn openString(t: *LineTokens, body_start: usize) void {
        t.lex.pos = body_start;
        const s = t.lex.stringRest();
        t.str_at = body_start;
        t.str_end = body_start + s.body.len;
        t.str_close = s.closed;
        t.in_str = true;
        t.state.in_string = !s.closed;
    }

    fn push(t: *LineTokens, start: usize, end: usize, class: TokenClass) void {
        t.pushAs(start, end, class, false);
    }

    fn pushAs(t: *LineTokens, start: usize, end: usize, class: TokenClass, refused: bool) void {
        if (end <= start) return;
        t.queue[t.queued] = .{ .start = start, .end = end, .class = class, .refused = refused };
        t.queued += 1;
    }

    /// The string's next piece: text up to a `${`, then the `${`, the
    /// name and the `}` (the interpreter's rule in `stringNode`: braces
    /// always, a backslash escapes the next byte).
    fn stringPiece(t: *LineTokens) void {
        const src = t.lex.src;
        var i = t.str_at;
        while (i < t.str_end) : (i += 1) {
            if (src[i] == '\\') {
                i += 1;
                continue;
            }
            if (src[i] == '$' and i + 1 < t.str_end and src[i + 1] == '{') break;
        }
        i = @min(i, t.str_end);
        if (i > t.str_at) {
            t.push(t.str_at, i, .string);
            t.str_at = i;
            return;
        }
        if (i < t.str_end) {
            // A `${` with its `}` on this line: three spans. Without one
            // the interpreter refuses the string; its `${` is still marked
            // and what follows is string.
            const close = std.mem.indexOfScalarPos(u8, src[0..t.str_end], i + 2, '}');
            t.pushAs(i, i + 2, .interp, close == null);
            if (close) |c| {
                t.push(i + 2, c, .variable);
                t.push(c, c + 1, .interp);
                t.str_at = c + 1;
            } else t.str_at = i + 2;
            return;
        }
        // The text is done: the closing quote, and code again.
        t.in_str = false;
        if (t.str_close) t.push(t.str_end, t.str_end + 1, .string);
        t.lex.pos = t.str_end + @intFromBool(t.str_close);
    }

    fn word(t: *LineTokens, w: []const u8) TokenClass {
        if (w.len > 1 and w[w.len - 1] == ':') return .key;
        if (isKeyword(w)) return .keyword;
        if (w.len == 1 and std.mem.indexOfScalar(u8, "+-*/%!", w[0]) != null) return .operator;
        return switch (t.after) {
            .def => .command,
            .bind => .variable,
            .none => if (t.command_pos) .command else .plain,
        };
    }

    fn token(t: *LineTokens) bool {
        Parser.skipSpace(&t.lex);
        const start = t.lex.pos;
        const tok = t.lex.next();
        const end = t.lex.pos;
        const src = t.lex.src;
        var opens_stage = false;
        var after: @TypeOf(t.after) = .none;
        switch (tok) {
            .lparen, .lbrace => t.state.open(false),
            .lbracket => t.state.open(true),
            .rparen, .rbrace, .rbracket => t.state.close(),
            else => {},
        }
        const class: TokenClass = switch (tok) {
            .eof => {
                // `next` steps over a comment silently: it is the rest
                // of the line from where the token would have started.
                if (start < src.len and src[start] == '#') {
                    t.push(start, src.len, .comment);
                    return true;
                }
                return false;
            },
            .newline => return true,
            .string => {
                t.push(start, start + 1, .string);
                t.openString(start + 1);
                t.command_pos = false;
                t.after = .none;
                return true;
            },
            .number => .number,
            .var_ => .variable,
            .word => |w| blk: {
                const c = t.word(w);
                if (std.mem.eql(u8, w, "def")) after = .def;
                if (std.mem.eql(u8, w, "let") or std.mem.eql(u8, w, "for")) after = .bind;
                opens_stage = c == .keyword and (std.mem.eql(u8, w, "else") or std.mem.eql(u8, w, "try"));
                break :blk c;
            },
            .pipe, .arrow => blk: {
                opens_stage = true;
                break :blk .operator;
            },
            .lparen, .lbrace, .semi => blk: {
                opens_stage = true;
                break :blk .punct;
            },
            .rparen, .rbrace, .lbracket, .rbracket, .comma => .punct,
            .ret_arrow, .redirect, .question, .op, .neg, .tight => .operator,
        };
        t.pushAs(start, end, class, tok == .tight);
        t.command_pos = opens_stage;
        t.after = after;
        return true;
    }

    pub fn next(t: *LineTokens) ?TokenSpan {
        while (true) {
            if (t.taken < t.queued) {
                t.taken += 1;
                return t.queue[t.taken - 1];
            }
            t.queued = 0;
            t.taken = 0;
            if (t.in_str) {
                t.stringPiece();
                continue;
            }
            if (!t.token()) return null;
        }
    }
};

/// `class:text` per span, space-separated, and the state after the line.
fn spansText(line: []const u8, start: LineState, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var t = LineTokens.init(line, start);
    var last: usize = 0;
    while (t.next()) |s| {
        try std.testing.expect(s.start >= last and s.end > s.start and s.end <= line.len);
        last = s.end;
        try w.print("{s}:{s} ", .{ @tagName(s.class), line[s.start..s.end] });
    }
    try w.print("-> {s}", .{t.endState().name()});
    return w.buffered();
}

fn expectSpans(line: []const u8, start: LineState, want: []const u8) !void {
    var buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(want, try spansText(line, start, &buf));
}

test "highlight: the classes of a line of msh" {
    try expectSpans("ls /bin | where size > 4kb # big ones", .code, "command:ls plain:/bin operator:| command:where plain:size operator:> number:4kb comment:# big ones -> code");
    try expectSpans("let n = $a + 2", .code, "keyword:let variable:n operator:= variable:$a operator:+ number:2 -> code");
    try expectSpans("def greet [who] { echo \"hi ${who}!\" }", .code, "keyword:def command:greet punct:[ plain:who punct:] punct:{ command:echo string:\" string:hi  interp:${ variable:who interp:} string:! string:\" punct:} -> code");
    try expectSpans("{ name: \"Editor\", dock: true, order: 50 }", .code, "punct:{ key:name: string:\" string:Editor string:\" punct:, key:dock: keyword:true punct:, key:order: number:50 punct:} -> code");
    try expectSpans("if $x == 1 { a } else { b }", .code, "keyword:if variable:$x operator:== number:1 punct:{ command:a punct:} keyword:else punct:{ command:b punct:} -> code");
    try expectSpans("match $r { ok $v => echo $v, err _ => fail }", .code, "keyword:match variable:$r punct:{ keyword:ok variable:$v operator:=> command:echo variable:$v punct:, keyword:err plain:_ operator:=> command:fail punct:} -> code");
    // `#` begins a comment only where a token would; inside a word or a
    // string it is text.
    try expectSpans("echo a#b \"#x\"", .code, "command:echo plain:a#b string:\" string:#x string:\" -> code");
    try expectSpans("   # only a comment", .code, "comment:# only a comment -> code");
    try expectSpans("", .code, "-> code");
    try expectSpans("echo \"a\\\"b\\${c}\"", .code, "command:echo string:\" string:a\\\"b\\${c} string:\" -> code");
}

test "highlight: broken input still colours the rest" {
    // A half-typed string runs to the end and the next line starts in it.
    try expectSpans("echo \"unfinished ${x} text", .code, "command:echo string:\" string:unfinished  interp:${ variable:x interp:} string: text -> string");
    try expectSpans("still in it\" | count", .string, "string:still in it string:\" operator:| command:count -> code");
    try expectSpans("all string", .string, "string:all string -> string");
    // A `${` without its `}` is marked; what follows is the string's.
    try expectSpans("\"a ${b c\"", .code, "string:\" string:a  interp:${ string:b c string:\" -> code");
    // Unbalanced brackets and glued operators are only punctuation and
    // operators: nothing fails, nothing is skipped.
    try expectSpans("} ) ] { (", .code, "punct:} punct:) punct:] punct:{ punct:( -> code");
    try expectSpans("$a*2", .code, "variable:$a operator:* number:2 -> code");
    try expectSpans("echo $", .code, "command:echo variable:$ -> code");
    try expectSpans("a\\", .string, "string:a\\ -> string");
}

test "highlight: line by line agrees with the whole text across a multi-line string" {
    const src = "let s = \"one\ntwo ${x}\nthree\" | lines\n# done\necho \"a\" \"b\n\"";
    var state: LineState = .code;
    var states: [8]LineState = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |line| : (n += 1) {
        states[n] = state;
        var t = LineTokens.init(line, state);
        while (t.next()) |_| {}
        state = t.endState();
    }
    try std.testing.expectEqualSlices(LineState, &.{ .code, .string, .string, .code, .code, .string }, states[0..n]);
    try std.testing.expectEqual(LineState.code, state);
    // The interpreter reads the same text the same way: two strings
    // running across lines are each one value.
    var lx: Lexer = .{ .src = src };
    var strings: usize = 0;
    while (true) {
        const tok = lx.next();
        if (tok == .eof) break;
        if (tok == .string) strings += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), strings);
}

// ------------------------------------------------------------------ AST

pub const Node = union(enum) {
    let: struct { name: []const u8, shape: ?Shape, expr: *Node },
    def: struct { name: []const u8, params: []const []const u8, param_shapes: []const ?Shape, ret: ?Shape, body: *Node, src: []const u8 },
    if_: struct { cond: *Node, then: *Node, else_: ?*Node },
    for_: struct { name: []const u8, iter: *Node, body: *Node },
    while_: struct { cond: *Node, body: *Node },
    block: []const *Node,
    pipeline: Pipeline,
    call: Call,
    callv: Callv,
    lit: Value,
    word: []const u8,
    var_: []const u8,
    interp: []const StrPart,
    field: struct { base: *Node, name: []const u8 },
    list: []const *Node,
    record: []const RecField,
    binop: BinOp,
    unop: struct { op: enum { not, neg, bit_not }, operand: *Node },
    fn_: struct { params: []const []const u8, param_shapes: []const ?Shape, ret: ?Shape, body: *Node, implicit: bool, src: []const u8 },
    match_: Match,
    /// `shape S`: a shape as a value (its `$name`s resolved when evaluated).
    /// One term: a union is written `shape (a | b)`, since a `|` after
    /// it would otherwise be read as the union and never as the pipe.
    shape_lit: Shape,
    try_: *Node,
    unwrap: *Node,
};

const Pipeline = struct { stages: []const *Node, redirect: ?[]const u8 };
const RecField = struct { key: []const u8, value: *Node };
const Call = struct {
    name: []const u8,
    args: []const *Node,
    /// Which verb or command the name is, once the call has been made
    /// (see `verbOf`); a function of the program's is looked for first
    /// every time, since a name can be bound to one at any moment.
    verb: u8 = verb_unset,
};
const Callv = struct { callee: *Node, args: []const *Node };
const BinOp = struct { op: Op, lhs: *Node, rhs: *Node };
const StrPart = union(enum) { text: []const u8, var_: []const u8 };
const Match = struct { subject: *Node, shape: ?Shape, arms: []const Arm };
pub const Arm = struct { pat: Pattern, guard: ?*Node, body: *Node };
pub const Pattern = union(enum) {
    wild,
    bind: []const u8,
    lit: Value,
    ok: *const Pattern,
    err: *const Pattern,
    list: struct { items: []const Pattern, has_rest: bool, rest: ?[]const u8 },
    record: []const FieldPat,

    /// Matches every value (no guard considered).
    fn irrefutable(p: *const Pattern) bool {
        return p.* == .wild or p.* == .bind;
    }
};
const FieldPat = struct { key: []const u8, pat: ?Pattern };

// --------------------------------------------------------------- parser

const Parser = struct {
    it: *Interp,
    lex: Lexer,
    tok: Tok = .eof,
    peeked: bool = false,
    tok_start: usize = 0,
    /// Where the token at `tok_start` ends.
    tok_end: usize = 0,
    /// The text between the braces of the block most recently parsed.
    last_block_src: []const u8 = "",
    /// How deeply what is being read nests (`deeper`).
    depth: usize = 0,
    /// Tokens a check may still read before it gives up; null for no
    /// bound (the interpreter's own parse). Every loop of the parser ends
    /// at the end of its input, so an exhausted budget reads as that.
    budget: ?*usize = null,
    exhausted: bool = false,
    /// The bytes of `lex.src` the last refusal is about.
    err_start: usize = 0,
    err_end: usize = 0,
    /// The deepest stack frame `deeper` saw (the host tests measure
    /// what a level of nesting costs with it).
    low_frame: usize = std.math.maxInt(usize),
    /// Where each node read came from in `lex.src`, for a lint's reading
    /// (`parseSpans`); null for the interpreter's own parse, which pays a
    /// test of it per node and nothing more.
    spans: ?*Spans = null,
    /// The bytes of the token taken last: a node made from it alone
    /// (a literal, a name) has these.
    last_start: usize = 0,
    last_end: usize = 0,

    fn a(p: *Parser) std.mem.Allocator {
        return p.it.arena;
    }

    fn take(p: *Parser) Tok {
        const t = p.peekAt();
        p.peeked = false;
        p.last_start = p.tok_start;
        p.last_end = p.tok_end;
        return t;
    }

    fn setExpr(p: *Parser, on: bool) void {
        // Re-lex the lookahead under the new mode, since '>' and '-'
        // depend on it.
        if (p.peeked and p.lex.expr != on) {
            p.lex.pos = p.tok_start;
            p.peeked = false;
        }
        p.lex.expr = on;
    }

    fn peekAt(p: *Parser) Tok {
        if (!p.peeked) {
            skipSpace(&p.lex);
            p.tok_start = p.lex.pos;
            if (p.budget) |left| {
                if (left.* == 0) {
                    p.exhausted = true;
                    p.tok = .eof;
                    p.tok_end = p.tok_start;
                    p.peeked = true;
                    return p.tok;
                }
                left.* -= 1;
            }
            p.tok = p.lex.next();
            p.tok_end = p.lex.pos;
            p.peeked = true;
        }
        return p.tok;
    }

    /// Un-read the lookahead so the source is re-lexed from it.
    fn rewind(p: *Parser) void {
        p.lex.pos = p.tok_start;
        p.peeked = false;
    }

    fn skipSpace(l: *Lexer) void {
        while (l.pos < l.src.len and (l.src[l.pos] == ' ' or l.src[l.pos] == '\t' or l.src[l.pos] == '\r')) l.pos += 1;
    }

    /// A refusal, about the token read last (the one looked at, or the
    /// one just taken): its bytes are where the problem is shown.
    noinline fn syntax(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        return p.syntaxAt(p.tok_start, @max(p.tok_start, p.tok_end), fmt, args);
    }

    noinline fn syntaxAt(p: *Parser, start: usize, end: usize, comptime fmt: []const u8, args: anytype) Error {
        p.err_start = start;
        p.err_end = end;
        p.it.err_msg = std.fmt.allocPrint(p.a(), fmt, args) catch "syntax error";
        return Error.Syntax;
    }

    /// One level further into what nests (a bracket, a block, a `not`,
    /// an `else if`). The parser recurses, so without a bound a line of
    /// ten thousand `(` would overflow the stack of whichever domain is
    /// reading it; past `max_nesting` it is a refusal like any other.
    /// Paired with `p.depth -= 1` on the way out.
    fn deeper(p: *Parser) Error!void {
        if (@import("builtin").is_test) p.low_frame = @min(p.low_frame, @frameAddress());
        if (p.depth >= max_nesting) return p.syntax("this nests more than {d} deep; give part of it a name with `let` or `def`", .{max_nesting});
        p.depth += 1;
    }

    /// A whole program: statements to the end, with nothing left over.
    /// A `}` that closes nothing used to end the program there, and
    /// whatever followed it was never read at all.
    fn top(p: *Parser) Error![]const *Node {
        const stmts = try p.program();
        if (p.peekAt() == .rbrace) return p.syntax("this `}}` closes nothing: no `{{` is open before it", .{});
        return stmts;
    }

    fn mk(p: *Parser, n: Node) Error!*Node {
        const out = try p.a().create(Node);
        out.* = n;
        if (p.spans) |sp| try sp.put(p.a(), out, .{ .start = @intCast(p.last_start), .end = @intCast(p.last_end) });
        return out;
    }

    /// For a lint's reading: `n` runs from `start` to the end of the
    /// token taken last (a node made of several, whose `mk` saw only
    /// its last token).
    fn cover(p: *Parser, n: *Node, start: usize) Error!*Node {
        if (p.spans) |sp| try sp.put(p.a(), n, .{ .start = @intCast(@min(start, p.last_end)), .end = @intCast(p.last_end) });
        return n;
    }

    /// Where a node already read starts (a lint's reading only).
    fn startOf(p: *Parser, n: *const Node) usize {
        const sp = p.spans orelse return 0;
        return if (sp.get(n)) |s| s.start else p.last_start;
    }

    /// An operator that is not standing free. Said the same wherever it
    /// is met, since every such line read as something else before.
    fn tightErr(p: *Parser, op: []const u8) Error {
        return p.syntax("`{s}` needs a space on each side to be an operator: a {s} b", .{ op, op });
    }

    /// After an operand: an operator glued to it, or a `-$x` where a
    /// second operand cannot be, is a mistake to name.
    fn afterOperand(p: *Parser) Error!void {
        switch (p.peekAt()) {
            .tight => |op| return p.tightErr(op),
            .neg => return p.syntax("`-` needs a space on each side to subtract: a - b (`-$x` is the negative of $x)", .{}),
            else => {},
        }
    }

    fn isWord(t: Tok, s: []const u8) bool {
        return t == .word and std.mem.eql(u8, t.word, s);
    }

    fn program(p: *Parser) Error![]const *Node {
        var stmts: std.ArrayList(*Node) = .empty;
        while (true) {
            const t = p.peekAt();
            switch (t) {
                .eof => break,
                .semi, .newline => {
                    _ = p.take();
                    continue;
                },
                .rbrace => break,
                else => {
                    try stmts.append(p.a(), try p.stmt());
                    // A statement ends at a `;`, a new line or the
                    // block's end. `let b = $a -1` was two statements,
                    // the second one `-1`, and said nothing.
                    p.setExpr(false);
                    switch (p.peekAt()) {
                        .eof, .semi, .newline, .rbrace => {},
                        .tight => |op| return p.tightErr(op),
                        else => return p.syntax("the statement has ended and something follows it; put a `;` or an operator between them", .{}),
                    }
                },
            }
        }
        return stmts.items;
    }

    fn block(p: *Parser) Error!*Node {
        p.setExpr(false);
        if (p.peekAt() != .lbrace) return p.syntax("'{{' expected", .{});
        const open = p.tok_start;
        _ = p.take();
        const start = p.lex.pos;
        const stmts = try p.program();
        if (p.peekAt() != .rbrace) return p.syntax("'}}' expected", .{});
        p.last_block_src = std.mem.trim(u8, p.lex.src[start..p.tok_start], " \t\r\n");
        _ = p.take();
        return p.cover(try p.mk(.{ .block = stmts }), open);
    }

    /// `[a, b]`, or annotated: `[a: int, b: string | nothing]`, then an
    /// optional `-> shape` for what the function returns.
    const Params = struct { names: []const []const u8, shapes: []const ?Shape, ret: ?Shape };

    fn params(p: *Parser, what: []const u8) Error!Params {
        var names: std.ArrayList([]const u8) = .empty;
        var shapes: std.ArrayList(?Shape) = .empty;
        if (p.peekAt() == .lbracket) {
            _ = p.take();
            while (true) {
                p.setExpr(false);
                const q = p.take();
                switch (q) {
                    .rbracket => break,
                    .comma => continue,
                    .word => |w| {
                        const typed = w.len > 1 and w[w.len - 1] == ':';
                        const pname = if (typed) w[0 .. w.len - 1] else w;
                        for (names.items) |have| {
                            if (std.mem.eql(u8, have, pname)) return p.syntax("{s}: parameter `{s}` given twice", .{ what, pname });
                        }
                        try names.append(p.a(), pname);
                        try shapes.append(p.a(), if (typed) try p.shapeUnion() else null);
                    },
                    else => return p.syntax("{s}: parameter name expected", .{what}),
                }
            }
        }
        p.setExpr(false);
        var ret: ?Shape = null;
        if (p.peekAt() == .ret_arrow) {
            _ = p.take();
            ret = try p.shapeUnion();
        }
        return .{ .names = names.items, .shapes = shapes.items, .ret = ret };
    }

    fn stmt(p: *Parser) Error!*Node {
        try p.deeper();
        defer p.depth -= 1;
        p.setExpr(false);
        const t = p.peekAt();
        const s0 = p.tok_start;
        if (isWord(t, "let")) {
            _ = p.take();
            const name = p.take();
            if (name != .word) return p.syntax("let: name expected", .{});
            var nm = name.word;
            var shape: ?Shape = null;
            if (nm.len > 1 and nm[nm.len - 1] == ':') {
                nm = nm[0 .. nm.len - 1];
                shape = try p.shapeUnion();
            }
            p.setExpr(true);
            const eq = p.peekAt();
            if (eq != .op or eq.op != .assign) return p.syntax("let: '=' expected", .{});
            _ = p.take();
            const e = try p.expr();
            return p.cover(try p.mk(.{ .let = .{ .name = nm, .shape = shape, .expr = e } }), s0);
        }
        if (isWord(t, "def")) {
            _ = p.take();
            const name = p.take();
            if (name != .word) return p.syntax("def: name expected", .{});
            // A word the language reads for itself at the head of a
            // statement would never reach a function of that name.
            for ([_][]const u8{ "let", "def", "if", "for", "while" }) |kw| {
                if (std.mem.eql(u8, name.word, kw)) return p.syntax("def: `{s}` is the language's own word and cannot name a function", .{kw});
            }
            if (isKeywordStart(name.word)) return p.syntax("def: `{s}` is the language's own word and cannot name a function", .{name.word});
            const ps = try p.params("def");
            const body = try p.block();
            return p.cover(try p.mk(.{ .def = .{ .name = name.word, .params = ps.names, .param_shapes = ps.shapes, .ret = ps.ret, .body = body, .src = p.last_block_src } }), s0);
        }
        if (isWord(t, "if")) {
            _ = p.take();
            return p.ifRest();
        }
        if (isWord(t, "for")) {
            _ = p.take();
            const name = p.take();
            if (name != .word) return p.syntax("for: name expected", .{});
            if (!isWord(p.peekAt(), "in")) return p.syntax("for: 'in' expected", .{});
            _ = p.take();
            p.setExpr(true);
            const iter = try p.expr();
            const body = try p.block();
            return p.cover(try p.mk(.{ .for_ = .{ .name = name.word, .iter = iter, .body = body } }), s0);
        }
        if (isWord(t, "while")) {
            _ = p.take();
            p.setExpr(true);
            const cond = try p.expr();
            const body = try p.block();
            return p.cover(try p.mk(.{ .while_ = .{ .cond = cond, .body = body } }), s0);
        }
        return p.pipeline();
    }

    /// What follows an `if` already taken. A statement, and a value
    /// wherever a value can be written (`let x = if c { a } else { b }`,
    /// an argument in parentheses): the value of the branch taken, or
    /// nothing when none is.
    fn ifRest(p: *Parser) Error!*Node {
        const s0 = p.last_start; // the `if`, just taken
        p.setExpr(true);
        const cond = try p.expr();
        const then = try p.block();
        var else_: ?*Node = null;
        p.setExpr(false);
        if (isWord(p.peekAt(), "else")) {
            _ = p.take();
            if (isWord(p.peekAt(), "if")) {
                _ = p.take();
                // An `else if` chain is read by recursion: each link nests.
                try p.deeper();
                defer p.depth -= 1;
                else_ = try p.ifRest();
            } else else_ = try p.block();
        }
        return p.cover(try p.mk(.{ .if_ = .{ .cond = cond, .then = then, .else_ = else_ } }), s0);
    }

    fn pipeline(p: *Parser) Error!*Node {
        var stages: std.ArrayList(*Node) = .empty;
        var redirect: ?[]const u8 = null;
        while (true) {
            try stages.append(p.a(), try p.stage());
            p.setExpr(false);
            const t = p.peekAt();
            if (t == .pipe) {
                _ = p.take();
                continue;
            }
            if (t == .redirect) {
                _ = p.take();
                const w = p.take();
                if (w != .word) return p.syntax("'>' needs a path", .{});
                redirect = w.word;
            }
            break;
        }
        const n = try p.mk(.{ .pipeline = .{ .stages = stages.items, .redirect = redirect } });
        return if (p.spans != null) p.cover(n, p.startOf(stages.items[0])) else n;
    }

    /// A pipeline stage: a command call, a call of a function value
    /// (`$f args`, `$m.f args`), or a bare expression.
    fn stage(p: *Parser) Error!*Node {
        p.setExpr(false);
        const t = p.peekAt();
        if (t == .word and !isKeywordStart(t.word) and !looksNumeric(t.word)) {
            const name_at = p.tok_start;
            _ = p.take();
            var args: std.ArrayList(*Node) = .empty;
            const is_where = std.mem.eql(u8, t.word, "where");
            if (is_where) {
                p.setExpr(true);
                try args.append(p.a(), try p.expr());
            } else {
                try p.argList(&args);
            }
            const call = try p.cover(try p.mk(.{ .call = .{ .name = t.word, .args = args.items } }), name_at);
            return p.trailingUnwrap(call);
        }
        if (t == .var_) {
            const start = p.tok_start;
            p.setExpr(true);
            const callee = try p.postfix();
            p.setExpr(false);
            if (callee.* != .unwrap and argStart(p.peekAt())) {
                var args: std.ArrayList(*Node) = .empty;
                try p.argList(&args);
                const call = try p.cover(try p.mk(.{ .callv = .{ .callee = callee, .args = args.items } }), start);
                return p.trailingUnwrap(call);
            }
            // A stage that is just `$f` or `$m.f`: a function value there
            // is called with the pipeline's input (the only way to call a
            // function of no parameters); anything else is the value.
            if ((callee.* == .var_ or callee.* == .field) and stageEnd(p.peekAt())) {
                return p.cover(try p.mk(.{ .callv = .{ .callee = callee, .args = &.{} } }), start);
            }
            // Not a call: an expression that happens to start with $var.
            p.lex.pos = start;
            p.peeked = false;
        }
        p.setExpr(true);
        return p.expr();
    }

    fn argList(p: *Parser, out: *std.ArrayList(*Node)) Error!void {
        while (true) {
            p.setExpr(false);
            const n = p.peekAt();
            switch (n) {
                .eof, .pipe, .semi, .newline, .rparen, .rbrace, .redirect, .question => break,
                else => try out.append(p.a(), try p.arg()),
            }
        }
    }

    /// A trailing `?` unwraps the stage's result.
    fn trailingUnwrap(p: *Parser, n: *Node) Error!*Node {
        p.setExpr(false);
        if (p.peekAt() == .question) {
            _ = p.take();
            return p.cover(try p.mk(.{ .unwrap = n }), p.startOf(n));
        }
        return n;
    }

    /// Does this token end a stage? (`>` is not one here: after a bare
    /// `$x` it is a comparison, read in expression mode.)
    fn stageEnd(t: Tok) bool {
        return switch (t) {
            .eof, .pipe, .semi, .newline, .rparen, .rbrace => true,
            else => false,
        };
    }

    /// In command context: can this token begin an argument (as opposed
    /// to continuing an expression)?
    fn argStart(t: Tok) bool {
        return switch (t) {
            .word => |w| !(w.len == 1 and (w[0] == '+' or w[0] == '-' or w[0] == '*' or w[0] == '/' or w[0] == '%')) and
                !std.mem.eql(u8, w, "and") and !std.mem.eql(u8, w, "or") and bitWord(t, true) == null and bitWord(t, false) == null,
            .string, .number, .var_, .lparen, .lbracket, .lbrace, .neg => true,
            else => false,
        };
    }

    fn looksNumeric(w: []const u8) bool {
        if (w.len == 0) return false;
        if (std.ascii.isDigit(w[0])) return true;
        return w.len > 1 and w[0] == '-' and std.ascii.isDigit(w[1]);
    }

    fn isKeywordStart(w: []const u8) bool {
        for ([_][]const u8{ "true", "false", "null", "nothing", "not", "fn", "match", "try", "shape", "if", "bit-not" }) |kw| {
            if (std.mem.eql(u8, w, kw)) return true;
        }
        return false;
    }

    /// A command argument (command context: '>' is not an operator, '-x'
    /// is a flag word). A block is a function of `$it`.
    fn arg(p: *Parser) Error!*Node {
        const t = p.peekAt();
        switch (t) {
            .word => |w| {
                _ = p.take();
                if (std.mem.eql(u8, w, "true")) return p.mk(.{ .lit = .{ .bool = true } });
                if (std.mem.eql(u8, w, "false")) return p.mk(.{ .lit = .{ .bool = false } });
                if (std.mem.eql(u8, w, "null") or std.mem.eql(u8, w, "nothing")) return p.mk(.{ .lit = .nothing });
                if (std.mem.eql(u8, w, "shape")) {
                    const s0 = p.last_start;
                    return p.cover(try p.mk(.{ .shape_lit = try p.shapeTerm() }), s0);
                }
                return p.mk(.{ .lit = .{ .str = w } });
            },
            .number => |n| {
                _ = p.take();
                return p.mk(.{ .lit = n });
            },
            .string => |s| {
                _ = p.take();
                return p.stringNode(s);
            },
            .var_ => {
                p.setExpr(true);
                return p.postfix();
            },
            .neg => {
                p.setExpr(true);
                return p.unary();
            },
            .tight => |op| return p.tightErr(op),
            .lparen => {
                p.setExpr(true);
                return p.postfix();
            },
            .lbracket => {
                p.setExpr(true);
                return p.primary();
            },
            .lbrace => {
                _ = p.take();
                if (p.recordAhead()) return p.recordLit();
                p.rewind();
                const body = try p.block();
                return p.cover(try p.mk(.{ .fn_ = .{ .params = &.{}, .param_shapes = &.{}, .ret = null, .body = body, .implicit = true, .src = p.last_block_src } }), p.startOf(body));
            },
            else => return p.syntax("unexpected token in arguments", .{}),
        }
    }

    // Shapes.

    /// `S | S | …`
    fn shapeUnion(p: *Parser) Error!Shape {
        var alts: std.ArrayList(Shape) = .empty;
        try alts.append(p.a(), try p.shapeTerm());
        while (p.peekAt() == .pipe) {
            _ = p.take();
            try alts.append(p.a(), try p.shapeTerm());
        }
        if (alts.items.len == 1) return alts.items[0];
        return .{ .one_of = alts.items };
    }

    const shape_names = [_]struct { name: []const u8, shape: Shape }{
        .{ .name = "any", .shape = .any },           .{ .name = "nothing", .shape = .nothing }, .{ .name = "null", .shape = .nothing },
        .{ .name = "bool", .shape = .bool },         .{ .name = "int", .shape = .int },         .{ .name = "float", .shape = .float },
        .{ .name = "exact", .shape = .exact },       .{ .name = "string", .shape = .string },   .{ .name = "bytes", .shape = .bytes },
        .{ .name = "list", .shape = .list },         .{ .name = "record", .shape = .record },   .{ .name = "table", .shape = .table },
        .{ .name = "function", .shape = .function }, .{ .name = "result", .shape = .result },   .{ .name = "shape", .shape = .shape },
    };

    fn isShapeKeyword(w: []const u8) bool {
        for (shape_names) |sn| if (std.mem.eql(u8, w, sn.name)) return true;
        return std.mem.eql(u8, w, "ok") or std.mem.eql(u8, w, "err") or std.mem.eql(u8, w, "handle");
    }

    /// One shape: a type name, `handle [kind]`, `ok S` / `err S`, a bare
    /// or quoted word (an enumeration's member), `$name`, `[S]`,
    /// `{ key: S, … }`, or `(S | S)`.
    fn shapeTerm(p: *Parser) Error!Shape {
        try p.deeper();
        defer p.depth -= 1;
        p.setExpr(true);
        const t = p.take();
        switch (t) {
            .word => |w| {
                for (shape_names) |sn| {
                    if (std.mem.eql(u8, w, sn.name)) return sn.shape;
                }
                if (std.mem.eql(u8, w, "ok") or std.mem.eql(u8, w, "err")) {
                    const inner = try p.a().create(Shape);
                    inner.* = try p.shapeTerm();
                    return if (w[0] == 'o') .{ .ok = inner } else .{ .err = inner };
                }
                if (std.mem.eql(u8, w, "handle")) {
                    const n = p.peekAt();
                    if (n == .word and !std.mem.eql(u8, n.word, "ok") and !std.mem.eql(u8, n.word, "err")) {
                        for (shape_names) |sn| if (std.mem.eql(u8, n.word, sn.name)) return .handle;
                        _ = p.take();
                        return .{ .kind = n.word };
                    }
                    return .handle;
                }
                return .{ .word = w };
            },
            .string => |s| {
                const n = try p.stringNode(s);
                if (n.* != .lit or n.lit != .str) return p.syntax("shape: a plain string expected", .{});
                return .{ .word = n.lit.str };
            },
            .var_ => |name| return .{ .ref = name },
            .lbracket => {
                const inner = try p.a().create(Shape);
                inner.* = try p.shapeUnion();
                if (p.take() != .rbracket) return p.syntax("shape: ']' expected", .{});
                return .{ .list_of = inner };
            },
            .lparen => {
                const inner = try p.shapeUnion();
                if (p.take() != .rparen) return p.syntax("shape: ')' expected", .{});
                return inner;
            },
            .lbrace => {
                var fields: std.ArrayList(Shape.Field) = .empty;
                while (true) {
                    p.setExpr(true);
                    const n = p.peekAt();
                    switch (n) {
                        .rbrace => {
                            _ = p.take();
                            break;
                        },
                        .comma, .newline, .semi => {
                            _ = p.take();
                            continue;
                        },
                        .word => |w| {
                            _ = p.take();
                            if (w.len < 2 or w[w.len - 1] != ':') return p.syntax("shape: 'key:' expected, got '{s}'", .{w});
                            try fields.append(p.a(), .{ .key = w[0 .. w.len - 1], .shape = try p.shapeUnion() });
                        },
                        .eof => return p.syntax("shape: '}}' expected", .{}),
                        else => return p.syntax("shape: 'key:' expected", .{}),
                    }
                }
                return .{ .record_of = fields.items };
            },
            else => return p.syntax("shape expected", .{}),
        }
    }

    /// Where `raw` (a string token's text) starts in the source, so a
    /// refusal inside it can point at its own bytes; null when it is not
    /// a piece of the source.
    fn offsetIn(p: *const Parser, raw: []const u8) ?usize {
        const base = @intFromPtr(p.lex.src.ptr);
        const at = @intFromPtr(raw.ptr);
        if (at < base or at + raw.len > base + p.lex.src.len) return null;
        return at - base;
    }

    fn stringNode(p: *Parser, raw: []const u8) Error!*Node {
        var parts: std.ArrayList(StrPart) = .empty;
        var text: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        var plain = true;
        while (i < raw.len) : (i += 1) {
            const c = raw[i];
            if (c == '\\' and i + 2 < raw.len and raw[i + 1] == 'u' and raw[i + 2] == '{') {
                // `\u{1F600}`: a character by its code point, one to six
                // hex digits — what a keyboard cannot type.
                const from = i + 3;
                var j = from;
                while (j < raw.len and raw[j] != '}') j += 1;
                const cp = if (j < raw.len and j > from and j - from <= 6) std.fmt.parseInt(u21, raw[from..j], 16) catch null else null;
                var enc: [4]u8 = undefined;
                const n = if (cp) |v| std.unicode.utf8Encode(v, &enc) catch 0 else 0;
                if (n == 0) return p.syntax("in a string, `\\u{{...}}` wants a code point in hex, as `\\u{{e9}}`", .{});
                try text.appendSlice(p.a(), enc[0..n]);
                i = j;
                continue;
            }
            if (c == '\\' and i + 1 < raw.len) {
                i += 1;
                try text.append(p.a(), switch (raw[i]) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    else => raw[i],
                });
                continue;
            }
            // `${name}` is a variable's value, and `${name.field.0}`
            // reaches into it. The braces are the only way: there is
            // no bare `$name` in a string to mean one thing here and
            // another beside a dot or a hyphen.
            if (c == '$' and i + 1 < raw.len and raw[i + 1] == '{') {
                plain = false;
                if (text.items.len > 0) {
                    if (!std.unicode.utf8ValidateSlice(text.items)) return p.syntax("string is not valid UTF-8", .{});
                    try parts.append(p.a(), .{ .text = try p.a().dupe(u8, text.items) });
                    text.clearRetainingCapacity();
                }
                const from = i + 2;
                var j = from;
                while (j < raw.len and raw[j] != '}') j += 1;
                const here = p.offsetIn(raw);
                if (j == raw.len) {
                    if (here) |o| return p.syntaxAt(o + i, o + i + 2, "in a string, `${{` needs its `}}`", .{});
                    return p.syntax("in a string, `${{` needs its `}}`", .{});
                }
                const path = raw[from..j];
                var segs = std.mem.splitScalar(u8, path, '.');
                var first = true;
                while (segs.next()) |seg| : (first = false) {
                    const ok = seg.len > 0 and Lexer.nameEnd(seg, 0) == seg.len and
                        (!first or std.ascii.isAlphabetic(seg[0]) or seg[0] == '_');
                    if (!ok) {
                        if (here) |o| return p.syntaxAt(o + i, o + j + 1, "in a string, `${{...}}` holds a variable's name and its fields (${{name}}, ${{name.field}}), not '{s}'", .{path});
                        return p.syntax("in a string, `${{...}}` holds a variable's name and its fields (${{name}}, ${{name.field}}), not '{s}'", .{path});
                    }
                }
                try parts.append(p.a(), .{ .var_ = path });
                i = j;
                continue;
            }
            if (c == '$' and i + 1 < raw.len and (std.ascii.isAlphabetic(raw[i + 1]) or raw[i + 1] == '_')) {
                const end = Lexer.nameEnd(raw, i + 1);
                const o = p.offsetIn(raw) orelse return p.syntax("in a string a variable is written ${{{s}}}; for a dollar sign, \\$", .{raw[i + 1 .. end]});
                return p.syntaxAt(o + i, o + end, "in a string a variable is written ${{{s}}}; for a dollar sign, \\$", .{raw[i + 1 .. end]});
            }
            try text.append(p.a(), c);
        }
        if (!std.unicode.utf8ValidateSlice(text.items)) return p.syntax("string is not valid UTF-8", .{});
        if (plain) return p.mk(.{ .lit = .{ .str = text.items } });
        if (text.items.len > 0) try parts.append(p.a(), .{ .text = text.items });
        return p.mk(.{ .interp = parts.items });
    }

    // Expressions (expression context: operators live).

    fn expr(p: *Parser) Error!*Node {
        p.setExpr(true);
        return p.orExpr();
    }

    fn orExpr(p: *Parser) Error!*Node {
        var lhs = try p.andExpr();
        while (isWord(p.peekAt(), "or")) {
            _ = p.take();
            const rhs = try p.andExpr();
            lhs = try p.cover(try p.mk(.{ .binop = .{ .op = .@"or", .lhs = lhs, .rhs = rhs } }), p.startOf(lhs));
        }
        return lhs;
    }

    fn andExpr(p: *Parser) Error!*Node {
        var lhs = try p.notExpr();
        while (isWord(p.peekAt(), "and")) {
            _ = p.take();
            const rhs = try p.notExpr();
            lhs = try p.cover(try p.mk(.{ .binop = .{ .op = .@"and", .lhs = lhs, .rhs = rhs } }), p.startOf(lhs));
        }
        return lhs;
    }

    fn notExpr(p: *Parser) Error!*Node {
        if (isWord(p.peekAt(), "not")) {
            _ = p.take();
            const s0 = p.last_start;
            try p.deeper();
            defer p.depth -= 1;
            const operand = try p.notExpr();
            return p.cover(try p.mk(.{ .unop = .{ .op = .not, .operand = operand } }), s0);
        }
        return p.cmpExpr();
    }

    fn cmpExpr(p: *Parser) Error!*Node {
        const lhs = try p.addExpr();
        const t = p.peekAt();
        if (t == .op) switch (t.op) {
            .eq, .ne, .lt, .le, .gt, .ge => {
                _ = p.take();
                const rhs = try p.addExpr();
                return p.cover(try p.mk(.{ .binop = .{ .op = t.op, .lhs = lhs, .rhs = rhs } }), p.startOf(lhs));
            },
            else => {},
        };
        return lhs;
    }

    fn addExpr(p: *Parser) Error!*Node {
        var lhs = try p.mulExpr();
        while (true) {
            const t = p.peekAt();
            if (t == .op and (t.op == .add or t.op == .sub)) {
                _ = p.take();
                const rhs = try p.mulExpr();
                lhs = try p.cover(try p.mk(.{ .binop = .{ .op = t.op, .lhs = lhs, .rhs = rhs } }), p.startOf(lhs));
            } else if (bitWord(t, false)) |op| {
                _ = p.take();
                p.setExpr(true);
                const rhs = try p.mulExpr();
                lhs = try p.cover(try p.mk(.{ .binop = .{ .op = op, .lhs = lhs, .rhs = rhs } }), p.startOf(lhs));
            } else break;
        }
        return lhs;
    }

    fn mulExpr(p: *Parser) Error!*Node {
        var lhs = try p.unary();
        while (true) {
            try p.afterOperand();
            const t = p.peekAt();
            if (t == .op and (t.op == .mul or t.op == .div or t.op == .mod)) {
                _ = p.take();
                const rhs = try p.unary();
                lhs = try p.cover(try p.mk(.{ .binop = .{ .op = t.op, .lhs = lhs, .rhs = rhs } }), p.startOf(lhs));
            } else if (bitWord(t, true)) |op| {
                _ = p.take();
                p.setExpr(true);
                const rhs = try p.unary();
                lhs = try p.cover(try p.mk(.{ .binop = .{ .op = op, .lhs = lhs, .rhs = rhs } }), p.startOf(lhs));
            } else break;
        }
        return lhs;
    }

    fn unary(p: *Parser) Error!*Node {
        const t = p.peekAt();
        if (t == .neg) {
            _ = p.take();
            const s0 = p.last_start;
            try p.deeper();
            defer p.depth -= 1;
            p.setExpr(true);
            const operand = try p.unary();
            return p.cover(try p.mk(.{ .unop = .{ .op = .neg, .operand = operand } }), s0);
        }
        if (isWord(t, "bit-not")) {
            _ = p.take();
            const s0 = p.last_start;
            try p.deeper();
            defer p.depth -= 1;
            p.setExpr(true);
            const operand = try p.unary();
            return p.cover(try p.mk(.{ .unop = .{ .op = .bit_not, .operand = operand } }), s0);
        }
        return p.postfix();
    }

    /// Field access binds tighter than lexing: a '.' glued to the end of
    /// a primary (no space) is `.field`, read straight from the source,
    /// so bare words may still contain dots (hi.txt, 10.77.0.1). A `?`
    /// glued after that unwraps.
    fn postfix(p: *Parser) Error!*Node {
        var base = try p.primary();
        while (!p.peeked and p.lex.pos < p.lex.src.len) {
            const ch = p.lex.src[p.lex.pos];
            if (ch == '.') {
                p.lex.pos += 1;
                const start = p.lex.pos;
                while (p.lex.pos < p.lex.src.len and (std.ascii.isAlphanumeric(p.lex.src[p.lex.pos]) or p.lex.src[p.lex.pos] == '_' or p.lex.src[p.lex.pos] == '-')) p.lex.pos += 1;
                if (p.lex.pos == start) return p.syntax("field name expected after '.'", .{});
                p.last_end = p.lex.pos;
                base = try p.cover(try p.mk(.{ .field = .{ .base = base, .name = p.lex.src[start..p.lex.pos] } }), p.startOf(base));
            } else if (ch == '?') {
                p.lex.pos += 1;
                p.last_end = p.lex.pos;
                base = try p.cover(try p.mk(.{ .unwrap = base }), p.startOf(base));
            } else break;
        }
        return base;
    }

    /// The recursion of every bracket goes through here, so it is kept
    /// to a dispatch: the arms that build something big are functions of
    /// their own, and their temporaries are not on the stack of every
    /// level of a nested expression (a level cost 3 KB in ReleaseSafe
    /// before, a third of it this frame).
    fn primary(p: *Parser) Error!*Node {
        try p.deeper();
        defer p.depth -= 1;
        const t = p.take();
        switch (t) {
            .number, .string, .var_ => return p.atom(t),
            .word => |w| return p.wordPrimary(w),
            .lparen => {
                const inner = try p.pipeline();
                p.setExpr(true);
                if (p.peekAt() != .rparen) return p.syntax("')' expected", .{});
                _ = p.take();
                return inner;
            },
            .lbracket => return p.listLit(),
            .lbrace => {
                // `{ word: ...` is a record literal; anything else a block.
                if (p.recordAhead()) return p.recordLit();
                p.rewind();
                return p.block();
            },
            .tight => |op| return p.tightErr(op),
            else => return p.syntax("expression expected", .{}),
        }
    }

    noinline fn atom(p: *Parser, t: Tok) Error!*Node {
        return switch (t) {
            .number => |n| p.mk(.{ .lit = n }),
            .string => |s| p.stringNode(s),
            .var_ => |name| p.mk(.{ .var_ = name }),
            else => unreachable,
        };
    }

    noinline fn wordPrimary(p: *Parser, w: []const u8) Error!*Node {
        const s0 = p.last_start; // the word, just taken
        if (std.mem.eql(u8, w, "true")) return p.mk(.{ .lit = .{ .bool = true } });
        if (std.mem.eql(u8, w, "false")) return p.mk(.{ .lit = .{ .bool = false } });
        if (std.mem.eql(u8, w, "null") or std.mem.eql(u8, w, "nothing")) return p.mk(.{ .lit = .nothing });
        if (std.mem.eql(u8, w, "fn")) {
            const ps = try p.params("fn");
            const body = try p.block();
            return p.cover(try p.mk(.{ .fn_ = .{ .params = ps.names, .param_shapes = ps.shapes, .ret = ps.ret, .body = body, .implicit = false, .src = p.last_block_src } }), s0);
        }
        if (std.mem.eql(u8, w, "shape")) return p.cover(try p.mk(.{ .shape_lit = try p.shapeTerm() }), s0);
        if (std.mem.eql(u8, w, "match")) return p.cover(try p.matchExpr(), s0);
        if (std.mem.eql(u8, w, "if")) return p.ifRest();
        if (std.mem.eql(u8, w, "try")) {
            p.setExpr(false);
            const inner = if (p.peekAt() == .lbrace) try p.block() else blk: {
                p.setExpr(true);
                break :blk try p.postfix();
            };
            return p.cover(try p.mk(.{ .try_ = inner }), s0);
        }
        return p.mk(.{ .word = w });
    }

    noinline fn listLit(p: *Parser) Error!*Node {
        const s0 = p.last_start; // the `[`, just taken
        var items: std.ArrayList(*Node) = .empty;
        while (true) {
            p.setExpr(true);
            const n = p.peekAt();
            if (n == .rbracket) {
                _ = p.take();
                break;
            }
            if (n == .comma or n == .newline) {
                _ = p.take();
                continue;
            }
            if (n == .eof) return p.syntax("']' expected", .{});
            try items.append(p.a(), try p.expr());
        }
        return p.cover(try p.mk(.{ .list = items.items }), s0);
    }

    /// After a consumed '{': does a `word:` follow (past newlines)?
    fn recordAhead(p: *Parser) bool {
        var i = p.lex.pos;
        const src = p.lex.src;
        while (i < src.len and (src[i] == ' ' or src[i] == '\t' or src[i] == '\r' or src[i] == '\n')) i += 1;
        if (i >= src.len) return false;
        if (src[i] == '}') return false;
        while (i < src.len and Lexer.isWordChar(src[i]) and src[i] != ':') i += 1;
        return i < src.len and src[i] == ':';
    }

    fn recordLit(p: *Parser) Error!*Node {
        const s0 = p.last_start; // the `{`, just taken
        var fields: std.ArrayList(RecField) = .empty;
        while (true) {
            p.setExpr(true);
            const t = p.peekAt();
            switch (t) {
                .rbrace => {
                    _ = p.take();
                    break;
                },
                .comma, .newline, .semi => {
                    _ = p.take();
                    continue;
                },
                .word => |w| {
                    _ = p.take();
                    if (w.len < 2 or w[w.len - 1] != ':') return p.syntax("record: 'key:' expected, got '{s}'", .{w});
                    const key = w[0 .. w.len - 1];
                    // A record has one field of a name. Two were kept,
                    // and which one a `.name` found was the first.
                    for (fields.items) |f| {
                        if (std.mem.eql(u8, f.key, key)) return p.syntax("record: `{s}:` given twice", .{key});
                    }
                    const value = try p.expr();
                    try fields.append(p.a(), .{ .key = key, .value = value });
                },
                .eof => return p.syntax("'}}' expected", .{}),
                else => return p.syntax("record: 'key:' expected", .{}),
            }
        }
        return p.cover(try p.mk(.{ .record = fields.items }), s0);
    }

    // Pattern matching.

    /// `match expr { arm* }`, checked here for exhaustiveness: a
    /// catch-all arm, both `ok` and `err` with irrefutable insides, or
    /// both `true` and `false` — else a syntax error, not a runtime one.
    fn matchExpr(p: *Parser) Error!*Node {
        p.setExpr(true);
        const subject = try p.expr();
        // `match v: shape { … }`: the arms must cover the shape, which is
        // checked where the match runs (the shape may be a `$name`).
        var shape: ?Shape = null;
        if (subject.* == .word and subject.word.len > 1 and subject.word[subject.word.len - 1] == ':') {
            // A bare word keeps its colon as one token (`dir:`, `5:`):
            // split it, and read what is left as the lexer would have.
            const w = subject.word[0 .. subject.word.len - 1];
            subject.* = if (Lexer.parseNumber(w)) |n| .{ .lit = n } else if (std.mem.eql(u8, w, "true")) .{ .lit = .{ .bool = true } } else if (std.mem.eql(u8, w, "false")) .{ .lit = .{ .bool = false } } else if (std.mem.eql(u8, w, "null") or std.mem.eql(u8, w, "nothing")) .{ .lit = .nothing } else .{ .word = w };
            shape = try p.shapeUnion();
        } else if (isWord(p.peekAt(), ":")) {
            _ = p.take();
            shape = try p.shapeUnion();
        }
        p.setExpr(false);
        if (p.peekAt() != .lbrace) return p.syntax("match: '{{' expected", .{});
        _ = p.take();
        var arms: std.ArrayList(Arm) = .empty;
        // Where each arm is, for a lint's reading.
        var arm_spans: std.ArrayList(SrcSpan) = .empty;
        var catch_all = false;
        var ok_all = false;
        var err_all = false;
        var true_lit = false;
        var false_lit = false;
        while (true) {
            p.setExpr(true);
            const t = p.peekAt();
            if (t == .rbrace) {
                _ = p.take();
                break;
            }
            if (t == .newline or t == .semi or t == .comma) {
                _ = p.take();
                continue;
            }
            if (t == .eof) return p.syntax("match: '}}' expected", .{});
            const arm_at = p.tok_start;
            const pat = try p.pattern();
            var guard: ?*Node = null;
            p.setExpr(true);
            if (isWord(p.peekAt(), "if")) {
                _ = p.take();
                guard = try p.expr();
            }
            p.setExpr(true);
            if (p.peekAt() != .arrow) return p.syntax("match: '=>' expected after the pattern", .{});
            _ = p.take();
            const body = try p.armBody();
            if (guard == null) {
                if (pat.irrefutable()) catch_all = true;
                if (pat == .ok and pat.ok.irrefutable()) ok_all = true;
                if (pat == .err and pat.err.irrefutable()) err_all = true;
                if (pat == .lit and pat.lit == .bool) {
                    if (pat.lit.bool) true_lit = true else false_lit = true;
                }
            }
            try arms.append(p.a(), .{ .pat = pat, .guard = guard, .body = body });
            if (p.spans != null) try arm_spans.append(p.a(), .{ .start = @intCast(arm_at), .end = @intCast(p.last_end) });
        }
        if (p.spans) |sp| for (arms.items, arm_spans.items) |*arm, s| try sp.put(p.a(), arm, s);
        if (arms.items.len == 0) return p.syntax("match: no arms", .{});
        if (shape == null and !catch_all and !(ok_all and err_all) and !(true_lit and false_lit)) {
            if (ok_all) return p.syntax("match: not exhaustive — no `err _ =>` arm", .{});
            if (err_all) return p.syntax("match: not exhaustive — no `ok _ =>` arm", .{});
            return p.syntax("match: not exhaustive — add a `_ =>` arm", .{});
        }
        return p.mk(.{ .match_ = .{ .subject = subject, .shape = shape, .arms = arms.items } });
    }

    /// An arm's body: a block, or one statement on the same line (an
    /// `if`, a `let`, a pipeline …).
    fn armBody(p: *Parser) Error!*Node {
        p.setExpr(false);
        if (p.peekAt() == .lbrace) {
            _ = p.take();
            const is_record = p.recordAhead();
            p.rewind();
            if (!is_record) return p.block();
        }
        return p.stmt();
    }

    fn pattern(p: *Parser) Error!Pattern {
        try p.deeper();
        defer p.depth -= 1;
        p.setExpr(true);
        const t = p.take();
        switch (t) {
            .word => |w| {
                if (std.mem.eql(u8, w, "_")) return .wild;
                if (std.mem.eql(u8, w, "true")) return .{ .lit = .{ .bool = true } };
                if (std.mem.eql(u8, w, "false")) return .{ .lit = .{ .bool = false } };
                // The absent value is written `null` in data and may be
                // written `nothing` in code — the name the language gives
                // it; until 2026-09-17 a `nothing` arm was the *string*
                // "nothing" and silently never matched.
                if (std.mem.eql(u8, w, "null") or std.mem.eql(u8, w, "nothing")) return .{ .lit = .nothing };
                if (std.mem.eql(u8, w, "ok") or std.mem.eql(u8, w, "err")) {
                    const inner = try p.a().create(Pattern);
                    inner.* = try p.pattern();
                    return if (w[0] == 'o') .{ .ok = inner } else .{ .err = inner };
                }
                return .{ .lit = .{ .str = w } };
            },
            .var_ => |name| return .{ .bind = name },
            .number => |n| return .{ .lit = n },
            .string => |s| {
                const n = try p.stringNode(s);
                if (n.* != .lit) return p.syntax("pattern: a plain string expected", .{});
                return .{ .lit = n.lit };
            },
            .lbracket => {
                var items: std.ArrayList(Pattern) = .empty;
                var has_rest = false;
                var rest: ?[]const u8 = null;
                while (true) {
                    p.setExpr(true);
                    const n = p.peekAt();
                    if (n == .rbracket) {
                        _ = p.take();
                        break;
                    }
                    if (n == .comma or n == .newline) {
                        _ = p.take();
                        continue;
                    }
                    if (n == .eof) return p.syntax("pattern: ']' expected", .{});
                    if (has_rest) return p.syntax("pattern: '..' must be last", .{});
                    if (isWord(n, "..")) {
                        _ = p.take();
                        has_rest = true;
                        if (p.peekAt() == .var_) rest = p.take().var_;
                        continue;
                    }
                    try items.append(p.a(), try p.pattern());
                }
                return .{ .list = .{ .items = items.items, .has_rest = has_rest, .rest = rest } };
            },
            .lbrace => {
                var fields: std.ArrayList(FieldPat) = .empty;
                while (true) {
                    p.setExpr(true);
                    const n = p.peekAt();
                    switch (n) {
                        .rbrace => {
                            _ = p.take();
                            break;
                        },
                        .comma, .newline => {
                            _ = p.take();
                            continue;
                        },
                        .word => |w| {
                            _ = p.take();
                            if (w.len > 1 and w[w.len - 1] == ':') {
                                try fields.append(p.a(), .{ .key = w[0 .. w.len - 1], .pat = try p.pattern() });
                            } else try fields.append(p.a(), .{ .key = w, .pat = null });
                        },
                        else => return p.syntax("pattern: 'key:' or a field name expected", .{}),
                    }
                }
                return .{ .record = fields.items };
            },
            else => return p.syntax("pattern expected", .{}),
        }
    }
};

// ---------------------------------------------------------------- check

/// How deep the parser goes into what nests (brackets, blocks, `not`s,
/// `else if`s) before it refuses (`Parser.deeper`): far past anything
/// written by hand, and far short of the stack of a domain that parses
/// (the host test below measures what a level costs).
pub const max_nesting = 64;

pub const Severity = enum(u8) { err, warn };

/// One thing wrong with a program, by the bytes of the source it is
/// about. `end` may equal `start`: a problem at the end of the text.
pub const Problem = struct { start: usize, end: usize, severity: Severity = .err, msg: []const u8 };

/// At most this many problems are reported for one text.
pub const max_problems = 64;

/// The line starts of a source, in order: where `check` may begin a
/// parse again after a refusal.
const LineWalk = struct {
    src: []const u8,
    /// The start of the line `state` is for.
    at: usize = 0,
    state: LineState = .code,

    /// The first line start after the line holding `pos` at which
    /// nothing is open: in code, no bracket open. Null when none is.
    fn restartAfter(w: *LineWalk, pos: usize) ?usize {
        while (true) {
            const nl = std.mem.indexOfScalarPos(u8, w.src, w.at, '\n') orelse return null;
            var t = LineTokens.init(w.src[w.at..nl], w.state);
            while (t.next()) |_| {}
            w.state = t.endState();
            w.at = nl + 1;
            if (w.at > pos and w.state.top()) return w.at;
        }
    }
};

var check_ctx: u8 = 0;
fn checkCall(_: *anyopaque, _: *Interp, _: []const u8, _: []const Value, _: ?Value) Error!?Value {
    return null;
}

/// What is wrong with `src` as a program, without running any of it:
/// every refusal the parser makes, by position, in order. One refusal
/// spoils only its own statement: the parse begins again at the next
/// line that starts in code with no bracket open, so two broken lines
/// are two problems. The lexer's own refusals (an operator glued to a
/// value, a `${` with no `}`) are added where no parse reached them.
/// Everything is made in `arena`, which the caller resets; the parse is
/// bounded in depth (`max_nesting`) and in tokens read, so no text can
/// take it past its stack or keep it going.
pub fn check(arena: std.mem.Allocator, src: []const u8) Error![]const Problem {
    var it = Interp.init(arena, arena, .{ .ctx = &check_ctx, .call = checkCall });
    var problems: std.ArrayList(Problem) = .empty;
    var walk: LineWalk = .{ .src = src };
    // A token costs at least a byte; re-reading one under the other mode
    // and lookahead read some more than once, never sixteen times.
    var budget: usize = 16 * src.len + 1024;
    var from: usize = 0;
    while (problems.items.len < max_problems) {
        var p = Parser{ .it = &it, .lex = .{ .src = src, .pos = from }, .budget = &budget };
        const failed = if (p.top()) |_| false else |e| switch (e) {
            Error.Syntax => true,
            Error.OutOfMemory => return e,
            // Nothing runs, so nothing else is expected; were it to come,
            // it is a problem to show, not a reason to stop the checker.
            Error.Runtime, Error.Exit => true,
        };
        if (p.exhausted) {
            try problems.append(arena, .{ .start = p.tok_start, .end = p.tok_start, .severity = .warn, .msg = "checking stopped here: the text is too involved to read in one go" });
            break;
        }
        if (!failed) break;
        try problems.append(arena, .{ .start = p.err_start, .end = p.err_end, .msg = it.err_msg });
        from = walk.restartAfter(@max(p.err_start, p.err_end -| 1)) orelse break;
    }
    try lexRefusals(arena, src, &problems);
    std.mem.sort(Problem, problems.items, {}, struct {
        fn before(_: void, x: Problem, y: Problem) bool {
            return x.start < y.start;
        }
    }.before);
    return problems.items;
}

/// What the lexer refuses (an operator glued to a value, a `${` with no
/// `}` on its line), where none of `problems` covers it: no parse came to
/// it (it was past a refusal in the same statement) or said it otherwise.
pub fn lexRefusals(arena: std.mem.Allocator, src: []const u8, problems: *std.ArrayList(Problem)) Error!void {
    var at: usize = 0;
    var state: LineState = .code;
    while (at <= src.len and problems.items.len < max_problems) {
        const nl = std.mem.indexOfScalarPos(u8, src, at, '\n') orelse src.len;
        var t = LineTokens.init(src[at..nl], state);
        while (t.next()) |span| {
            if (!span.refused) continue;
            const s = at + span.start;
            const e = at + span.end;
            var covered = false;
            for (problems.items) |q| covered = covered or (s < @max(q.end, q.start + 1) and q.start < e);
            if (covered or problems.items.len >= max_problems) continue;
            const text = src[s..e];
            const msg = if (std.mem.eql(u8, text, "${"))
                "in a string, `${` needs its `}`"
            else
                try std.fmt.allocPrint(arena, "`{s}` needs a space on each side to be an operator: a {s} b", .{ text, text });
            try problems.append(arena, .{ .start = s, .end = e, .msg = msg });
        }
        state = t.endState();
        at = nl + 1;
    }
}

// ------------------------------------------------------- a lint's reading

/// Bytes of a source: where a node, or a match's arm, was read from.
pub const SrcSpan = struct { start: u32, end: u32 };
/// Each node of a reading (and each `Arm` of a match) to its bytes,
/// keyed by its address.
pub const Spans = std.AutoHashMapUnmanaged(*const anyopaque, SrcSpan);

/// A whole program as the parser reads it, with where every node came
/// from: what a lint walks (lib/lint.zig). A name in a node (a `$var`'s,
/// a `let`'s, a record key) is a slice of the source itself, so its own
/// bytes are known from its address too.
pub const Parsed = struct { stmts: []const *Node, spans: Spans };

/// Read `src` for a lint: the statements and their spans, or null when
/// it does not parse (what is wrong is `check`'s to say). Bounded as
/// `check` is, in nesting and in tokens read; everything is made in
/// `arena`.
pub fn parseSpans(arena: std.mem.Allocator, src: []const u8) Error!?Parsed {
    var it = Interp.init(arena, arena, .{ .ctx = &check_ctx, .call = checkCall });
    var spans: Spans = .empty;
    // About a node for every four bytes: room made once, not doubled into
    // the arena (where every smaller table would stay).
    try spans.ensureTotalCapacity(arena, @intCast(@min(src.len / 4 + 16, 1 << 20)));
    var budget: usize = 16 * src.len + 1024;
    var p = Parser{ .it = &it, .lex = .{ .src = src }, .budget = &budget, .spans = &spans };
    const stmts = p.top() catch |e| switch (e) {
        Error.OutOfMemory => return e,
        else => return null,
    };
    if (p.exhausted) return null;
    return .{ .stmts = stmts, .spans = spans };
}

/// Does the shape name a `$shape`, which only the place it runs knows?
pub fn shapeHasRef(s: Shape) bool {
    return switch (s) {
        .ref => true,
        .list_of, .ok, .err => |inner| shapeHasRef(inner.*),
        .one_of => |alts| for (alts) |alt| {
            if (shapeHasRef(alt)) break true;
        } else false,
        .record_of => |fields| for (fields) |f| {
            if (shapeHasRef(f.shape)) break true;
        } else false,
        else => false,
    };
}

/// What the arms of a `match v: S { ... }` leave of S uncovered, as it
/// would be said where the match runs ("the arms do not cover ..."), by
/// the rule it runs by (`Interp.uncovered`). Null when they cover it, when
/// the match has no shape (the parser checked it), or when S names a
/// `$shape`. Decided before it runs, since the match refuses whatever
/// value comes: one that has the shape finds a case uncovered, and one
/// that has not fails the shape.
pub fn matchUncovered(arena: std.mem.Allocator, node: *const Node) Error!?[]const u8 {
    if (node.* != .match_) return null;
    const m = &node.match_;
    const s = m.shape orelse return null;
    if (shapeHasRef(s)) return null;
    var it = Interp.init(arena, arena, .{ .ctx = &check_ctx, .call = checkCall });
    var pats: std.ArrayList(*const Pattern) = .empty;
    for (m.arms) |*arm| if (arm.guard == null) try pats.append(arena, &arm.pat);
    const missing = (try it.uncovered(s, pats.items)) orelse return null;
    return try missing.text(arena);
}

/// The two values a literal pattern could match are the same.
pub fn sameLiteral(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return valueEql(a, b);
}

// ------------------------------------------------------------------ tests

const TestHost = struct {
    saved_path: []const u8 = "",
    saved_text: []const u8 = "",
    closed: usize = 0,
    dropped: usize = 0,
    last_dropped: u64 = 0,
    reads: usize = 0,
    text_source: Source = undefined,
    stream_source: Source = undefined,
    streamed: usize = 0,

    fn call(ctx: *anyopaque, it: *Interp, name: []const u8, args: []const Value, input: ?Value) Error!?Value {
        const self: *TestHost = @ptrCast(@alignCast(ctx));
        if (try DocHost.mshexact.call(it, name, args, input)) |v| return v;
        if (std.mem.eql(u8, name, "ls")) {
            const cols = [_][]const u8{ "name", "type", "size" };
            const rows = [_][]const Value{
                &.{ .{ .str = "hi.txt" }, .{ .str = "file" }, .{ .int = 27 } },
                &.{ .{ .str = "big.bin" }, .{ .str = "file" }, .{ .int = 8192 } },
                &.{ .{ .str = "sub" }, .{ .str = "dir" }, .{ .int = 0 } },
            };
            return .{ .table = .{ .cols = try it.arena.dupe([]const u8, &cols), .rows = try it.arena.dupe([]const Value, &rows) } };
        }
        if (std.mem.eql(u8, name, "stat")) {
            const keys = [_][]const u8{ "type", "size" };
            const vals = [_]Value{ .{ .str = "dir" }, .{ .int = 0 } };
            return .{ .record = .{ .keys = try it.arena.dupe([]const u8, &keys), .vals = try it.arena.dupe(Value, &vals) } };
        }
        if (std.mem.eql(u8, name, "save")) {
            self.saved_path = try std.testing.allocator.dupe(u8, args[0].str);
            self.saved_text = try std.testing.allocator.dupe(u8, args[1].str);
            return .nothing;
        }
        if (std.mem.eql(u8, name, "open")) {
            // The world decides: a result, with the protocol's word.
            const path = args[0].str;
            if (std.mem.eql(u8, path, "lib/math.msh")) return try it.mkResult(true, .{ .str = math_module });
            if (std.mem.eql(u8, path, "lib/self.msh")) return try it.mkResult(true, .{ .str = "let me = (use lib/self.msh)" });
            if (std.mem.eql(u8, path, "lib/bad.msh")) return try it.mkResult(true, .{ .str = "def f { 1 }; frobnicate" });
            return try it.mkResult(false, .{ .str = "not_found" });
        }
        // `module NAME`: a bare name is looked up in the store; a path
        // is the host's `open`.
        if (std.mem.eql(u8, name, "module")) {
            const mname = args[0].str;
            if (std.mem.indexOfScalar(u8, mname, '/') != null) return null;
            if (std.mem.eql(u8, mname, "math")) return try it.mkResult(true, .{ .str = math_module });
            // The real library, as the archive ships it.
            if (std.mem.eql(u8, mname, "std-math")) return try it.mkResult(true, .{ .str = @embedFile("msh/math.msh") });
            return try it.mkResult(false, .{ .str = "not_found" });
        }
        // `text-lines N`: the lines of a text of N lines that exists
        // nowhere: the host makes each piece when it is read.
        if (std.mem.eql(u8, name, "text-lines")) {
            self.text_source = .{ .ctx = ctx, .read = readText };
            return try it.mkResult(true, try it.linesOf(&self.text_source, args[0]));
        }
        // `stream-lines $sock`: what comes over a connection, a line
        // at a time. The host's stream is one for all its sockets, and
        // is read onward only: what one walk took is gone for the next.
        if (std.mem.eql(u8, name, "stream-lines")) {
            self.stream_source = .{ .ctx = ctx, .next = nextStreamed };
            return try it.itemsFrom(&self.stream_source, args[0]);
        }
        // `call-with F ARG N`: a host that calls a function itself, as
        // a server does for each request, and answers with the last.
        if (std.mem.eql(u8, name, "call-with")) {
            var last: Value = .nothing;
            var n = args[2].int;
            while (n > 0) : (n -= 1) last = try it.callValue(args[0], &.{args[1]}, null, &.{"req"});
            return last;
        }
        if (std.mem.eql(u8, name, "fails")) return it.fail("fails: as asked", .{});
        if (std.mem.eql(u8, name, "lies")) return .{ .int = 1 };
        // Handles: `open-sock N` makes one; `close-sock $h` closes it;
        // dropped handles count in `dropped`.
        if (std.mem.eql(u8, name, "open-sock")) return try it.newHandle("socket", @intCast(args[0].int), ctx, dropSock);
        if (std.mem.eql(u8, name, "close-sock")) {
            it.closeHandle(args[0]);
            self.closed += 1;
            return .nothing;
        }
        return null;
    }

    /// Line k is "row " and k as eight digits: 13 bytes with its end.
    fn readText(ctx: *anyopaque, _: *Interp, arg: Value, off: u64, buf: []u8) Error!usize {
        const self: *TestHost = @ptrCast(@alignCast(ctx));
        self.reads += 1;
        const total: u64 = @as(u64, @intCast(arg.int)) * 13;
        var n: usize = 0;
        while (n < buf.len and off + n < total) : (n += 1) {
            const at = off + n;
            var line: [13]u8 = undefined;
            _ = std.fmt.bufPrint(&line, "row {d:0>8}\n", .{at / 13}) catch unreachable;
            buf[n] = line[@intCast(at % 13)];
        }
        // The last line has no end, as a file's last line may not.
        if (n > 0 and off + n == total) n -= 1;
        return n;
    }

    fn nextStreamed(ctx: *anyopaque, it: *Interp, arg: Value) Error!?Value {
        const self: *TestHost = @ptrCast(@alignCast(ctx));
        if (arg != .handle or arg.handle.closed) return it.fail("stream-lines: the socket is closed", .{});
        if (self.streamed == 6) return null;
        self.streamed += 1;
        return .{ .str = try std.fmt.allocPrint(it.arena, "sent {d}", .{self.streamed}) };
    }

    fn dropSock(ctx: *anyopaque, kind: []const u8, id: u64) void {
        const self: *TestHost = @ptrCast(@alignCast(ctx));
        std.debug.assert(std.mem.eql(u8, kind, "socket"));
        self.dropped += 1;
        self.last_dropped = id;
    }

    const math_module =
        \\# a module: its bindings are its exports
        \\let version = 2
        \\def double [x] { $x * 2 }
        \\def quad [x] { double (double $x) }
        \\def fact [n] { if $n < 2 { 1 } else { $n * (fact ($n - 1)) } }
    ;

    /// What `ls` answers, as the host would declare it from its protocol
    /// types: the shape and the value come from one definition.
    const Entry = struct { name: []const u8, type: enum { file, dir }, size: i64 };
    const Stat = struct { type: enum { file, dir }, size: i64 };

    // Shapes are built once, at compile time (shapeOf and resultShape
    // run only there).
    const stat_shape = shapeOf(Stat);
    const ls_shape = shapeOf([]const Entry);
    const open_shape = resultShape(.string, .{ .word = "not_found" });

    fn signature(_: *anyopaque, name: []const u8) ?Signature {
        const path = Param{ .name = "path", .shape = .string };
        if (std.mem.eql(u8, name, "stat")) return .{ .params = &.{path}, .ret = stat_shape };
        if (std.mem.eql(u8, name, "ls")) return .{ .params = &.{.{ .name = "path", .shape = .string, .optional = true }}, .ret = ls_shape };
        if (std.mem.eql(u8, name, "open")) return .{ .params = &.{path}, .ret = open_shape };
        if (std.mem.eql(u8, name, "save")) return .{ .params = &.{ path, .{ .name = "text", .optional = true } }, .input = .{ .optional = .any }, .ret = .nothing };
        if (std.mem.eql(u8, name, "lies")) return .{ .ret = .string };
        return DocHost.mshexact.signature(name);
    }
};

const TestState = struct {
    arena_state: std.heap.ArenaAllocator,
    host: TestHost = .{},
    it: Interp = undefined,

    fn start(self: *TestState) void {
        self.host = .{};
        self.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.it = Interp.init(self.arena_state.allocator(), std.testing.allocator, .{ .ctx = &self.host, .call = TestHost.call, .signature = TestHost.signature });
    }

    fn stop(self: *TestState) void {
        self.it.deinit();
        self.arena_state.deinit();
    }
};

fn expectOut(it: *Interp, src: []const u8, expected: []const u8) !void {
    _ = it.run(src) catch |e| {
        std.debug.print("error {t}: {s}\n", .{ e, it.err_msg });
        return e;
    };
    try std.testing.expectEqualStrings(expected, it.out.items);
}

fn expectRuntime(it: *Interp, src: []const u8, msg: []const u8) !void {
    try std.testing.expectError(Error.Runtime, it.run(src));
    try std.testing.expectEqualStrings(msg, it.err_msg);
}

fn expectSyntax(it: *Interp, src: []const u8, msg: []const u8) !void {
    try std.testing.expectError(Error.Syntax, it.run(src));
    try std.testing.expectEqualStrings(msg, it.err_msg);
}

test "arithmetic, comparison, logic, units" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "1 + 2 * 3", "7\n");
    try expectOut(it, "(1 + 2) * 3", "9\n");
    try expectOut(it, "10 / 3", "3\n");
    try expectOut(it, "4kb", "4096\n");
    try expectOut(it, "3 > 2 and not false", "true\n");
    try expectOut(it, "1 == 1 or 1 == 2", "true\n");
    try expectOut(it, "\"a\" + \"b\"", "ab\n");
    try expectOut(it, "-5 + 2", "-3\n");
    try expectOut(it, "[1, 2] == [1, 2]", "true\n");
    try expectOut(it, "{ a: 1 } == { a: 1 }", "true\n");
}

test "let, if, for, while, interpolation" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "let x = 3; $x * 2", "6\n");
    try expectOut(it, "if $x == 3 { echo yes } else { echo no }", "yes\n");
    try expectOut(it, "if $x == 4 { echo yes } else if $x == 3 { echo three } else { echo no }", "three\n");
    try expectOut(it, "let n = 0; while $n < 3 { let n = $n + 1 }; $n", "3\n");
    try expectOut(it, "let seen = \"\"; for i in [1, 2, 3] { let seen = $seen + \"i=${i} \" }; $seen", "i=1 i=2 i=3 \n");
    try expectOut(it, "let name = \"moss\"; echo \"hello ${name}!\"", "hello moss!\n");
    // The loop variable outlives the loop, boxed once at the end.
    try expectOut(it, "for r in [{ a: 1 }, { a: 2 }] { $r.a }; $r.a", "2\n");
    // Rebinding the list a loop walks is safe: the old box waits for the
    // statement to end.
    try expectOut(it, "let l = [10, 20, 30]; for v in $l { let l = [$v] }; $l", "30\n");
}

test "pipelines over tables: where, sort-by, select, get, first, len" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "ls | len", "3\n");
    try expectOut(it, "ls | where size > 1kb | get name", "big.bin\n");
    try expectOut(it, "ls | where type == dir | select name", "name\n----\nsub\n");
    try expectOut(it, "ls | sort-by size --desc | first 1 | get name", "big.bin\n");
    try expectOut(it, "ls | sort-by name | get name", "big.bin\nhi.txt\nsub\n");
    try expectOut(it, "(ls | where name == \"hi.txt\").0.size", "27\n");
    try expectOut(it, "(stat data).type == dir", "true\n");
    try expectOut(it, "ls | reverse | first 1 | get type", "dir\n");
    try expectOut(it, "ls | keys", "name\ntype\nsize\n");
    try expectOut(it, "\"a\\nb\" | lines | len", "2\n");
    try expectOut(it, "[3, 1, 2] | where $it > 1 | len", "2\n");
    try expectOut(it, "ls | select name size", "name     size\n-------  ----\nhi.txt   27\nbig.bin  8192\nsub      0\n");
    try expectOut(it, "ls | where $it.size == 0 | get name", "sub\n");
}

test "redirection renders and saves through the host" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    defer std.testing.allocator.free(t.host.saved_path);
    defer std.testing.allocator.free(t.host.saved_text);
    const it = &t.it;
    try expectOut(it, "ls | get name > data/list.txt", "");
    try std.testing.expectEqualStrings("data/list.txt", t.host.saved_path);
    try std.testing.expectEqualStrings("hi.txt\nbig.bin\nsub\n", t.host.saved_text);
}

test "errors carry messages" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectRuntime(it, "frobnicate 1", "unknown command 'frobnicate'");
    try std.testing.expectError(Error.Syntax, it.run("if true { echo x"));
    try expectRuntime(it, "1 / 0", "division by zero");
    try expectRuntime(it, "$nope", "unknown variable $nope");
    // A script's path is a command name like any other: it reaches the
    // host whole, which may take it for a file (the shell does).
    try expectRuntime(it, "./x.msh a b", "unknown command './x.msh'");
    try expectRuntime(it, "data/test.msh", "unknown command 'data/test.msh'");
    try expectRuntime(it, "[1] | scripts/f.msh 1", "unknown command 'scripts/f.msh'");
}

test "strong typing: nothing coerces" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectRuntime(it, "if 1 { echo x }", "if: condition is a int, not a bool");
    try expectRuntime(it, "if \"yes\" { echo x }", "if: condition is a string, not a bool");
    try expectRuntime(it, "1 == \"1\"", "cannot compare a int with a string");
    try expectRuntime(it, "1 < \"2\"", "cannot order a int against a string");
    try expectRuntime(it, "true and 1", "and: condition is a int, not a bool");
    try expectRuntime(it, "1 + \"a\"", "cannot add a int and a string");
    try expectRuntime(it, "[1] | where $it", "where: condition is a int, not a bool");
    try expectRuntime(it, "ls | first \"2\"", "first: count is \"2\", not int");
    // nothing compares with anything (absence is a question worth asking).
    try expectOut(it, "null == 1", "false\n");
    try expectOut(it, "let x = null; $x == null", "true\n");
    // Explicit conversions are commands with typed results.
    try expectOut(it, "str 42", "42\n");
    try expectOut(it, "(int \"42\")? + 1", "43\n");
    try expectOut(it, "int nope", "err not a number: nope\n");
    try expectOut(it, "type 1; type \"s\"; type [1]; type (fn { 1 }); type (ok 1)", "result\n");
    try expectOut(it, "[(type 1), (type \"s\"), (type null), (type (ok 1))]", "int\nstring\nnothing\nresult\n");
}

test "strings are UTF-8, bytes are bytes" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "\"héllo\" | len", "5\n");
    try expectOut(it, "\"caf\\u{e9} \\u{D55C}\\u{ad6d} \\u{1f600}\"", "café 한국 😀\n");
    try expectOut(it, "\"e\\u{301}\" | to-bytes | len", "3\n");
    try expectSyntax(it, "\"\\u{d800}\"", "in a string, `\\u{...}` wants a code point in hex, as `\\u{e9}`");
    try expectSyntax(it, "\"\\u{110000}\"", "in a string, `\\u{...}` wants a code point in hex, as `\\u{e9}`");
    try expectSyntax(it, "\"\\u{zz}\"", "in a string, `\\u{...}` wants a code point in hex, as `\\u{e9}`");
    try expectOut(it, "\"héllo\" | to-bytes | len", "6\n");
    try expectOut(it, "\"héllo\" | to-bytes | from-bytes", "héllo\n");
    try expectOut(it, "\"héllo\" | to-bytes | from-bytes | type", "result\n");
    try expectOut(it, "(\"a\" | to-bytes) + (\"b\" | to-bytes) | from-bytes", "ab\n");
    try expectOut(it, "\"x\" | to-bytes", "<bytes: 1>\n");
    try expectRuntime(it, "\"a\" + (\"b\" | to-bytes)", "cannot add a string and a bytes");
    try expectRuntime(it, "\"a\" | to-bytes | to-data", "to-data: a bytes is not data (functions, results, handles and bytes never are)");
    try std.testing.expectError(Error.Syntax, it.run("\"\xff\""));
    try expectOut(it, "\"a,b,c\" | split \",\" | join \"-\"", "a-b-c\n");
}

test "record literals and the strict data parser" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    // At the prompt, a record is a value like any other.
    try expectOut(it, "{ a: 1, b: two }", "a: 1\nb: two\n");
    try expectOut(it, "{ a: 1, b: two }.b", "two\n");
    try expectOut(it, "{ x: (1 + 2) }.x", "3\n");
    try expectOut(it, "if true { echo block }", "block\n"); // braces still block

    // A unit file: the literal subset only.
    const unit =
        \\# the filesystem service
        \\{
        \\  image:  fs
        \\  arg:    1
        \\  budget: { kobj: 1mb, user: 4mb }
        \\  grant:  [log, bootfs]
        \\  give: [
        \\    { tag: buf,  shm: 1 }
        \\    { tag: key,  secret: conf/fs.key }
        \\    { tag: disk, unit: blk }
        \\  ]
        \\  restart: { policy: one-for-one, max: 5 }
        \\}
    ;
    const v = try it.parseData(unit);
    try std.testing.expect(v == .record);
    try std.testing.expectEqualStrings("fs", v.record.get("image").?.str);
    try std.testing.expectEqual(@as(i64, 4 * 1024 * 1024), v.record.get("budget").?.record.get("user").?.int);
    try std.testing.expectEqual(@as(usize, 3), v.record.get("give").?.list.len);
    try std.testing.expectEqualStrings("blk", v.record.get("give").?.list[2].record.get("unit").?.str);
    try std.testing.expectEqualStrings("log", v.record.get("grant").?.list[0].str);

    // Not data: refused, never evaluated.
    try std.testing.expectError(Error.Runtime, it.parseData("{ a: (ls | len) }"));
    try std.testing.expectError(Error.Runtime, it.parseData("{ a: $x }"));
    try std.testing.expectError(Error.Syntax, it.parseData("{ a: 1 } { b: 2 }"));
    try std.testing.expectError(Error.Syntax, it.parseData("echo hi"));
}

test "def: functions with parameters, $in, and persistence across lines" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "def twice [x] { $x * 2 }", "");
    try expectOut(it, "twice 21", "42\n");
    try expectOut(it, "def big { $in | where size > 1kb | get name }", "");
    try expectOut(it, "ls | big", "big.bin\n");
    try expectOut(it, "def greet [who] { echo \"hi ${who}\" }; greet moss", "hi moss\n");
    try expectRuntime(it, "twice 1 2", "twice: 1 argument(s) expected, got 2");
    // Recursion by name: the body finds `fact` in its scope when it runs.
    try expectOut(it, "def fact [n] { if $n < 2 { 1 } else { $n * (fact ($n - 1)) } }; fact 10", "3628800\n");
    // A function sees its scope as it is at call time, not at definition.
    try expectOut(it, "def f { $k }; let k = 1; f", "1\n");
    try expectOut(it, "let k = 2; f", "2\n");
    // Locals stay local: a let inside a body never touches the session.
    try expectOut(it, "def g { let k = 99; $k }; g; $k", "2\n");
}

test "functions are values: fn, closures, block arguments, higher-order verbs" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "let inc = fn [x] { $x + 1 }; $inc 41", "42\n");
    try expectOut(it, "$inc", "<fn fn [x]>\n");
    try expectOut(it, "[1, 2, 3] | map $inc", "2\n3\n4\n");
    try expectOut(it, "[1, 2, 3] | map { $it * 10 }", "10\n20\n30\n");
    try expectOut(it, "[1, 2, 3, 4] | filter { $it % 2 == 0 }", "2\n4\n");
    try expectOut(it, "[1, 2, 3, 4] | reduce 0 { $acc + $it }", "10\n");
    try expectOut(it, "[1, 2, 3, 4] | reduce 0 (fn [a, b] { $a + $b })", "10\n");
    try expectOut(it, "[1, 2, 3] | any { $it > 2 }", "true\n");
    try expectOut(it, "[1, 2, 3] | all { $it > 2 }", "false\n");
    try expectOut(it, "[1, 2, 3] | find { $it > 1 }", "2\n");
    try expectOut(it, "[1, 2, 3] | find { $it > 5 }", "");
    try expectOut(it, "range 0 5 | map { $it * $it } | reduce 0 { $acc + $it }", "30\n");
    // Tables flow through map and filter as records.
    try expectOut(it, "ls | filter { $it.size > 0 } | map { $it.name }", "hi.txt\nbig.bin\n");
    try expectOut(it, "ls | map { { n: $it.name, big: ($it.size > 1kb) } } | where big | get n", "big.bin\n");
    // A closure snapshots the locals of the function that made it.
    try expectOut(it, "def adder [n] { fn [x] { $x + $n } }; let add5 = (adder 5); $add5 10", "15\n");
    try expectOut(it, "def scale [k] { $in | map { $it * $k } }; [1, 2] | scale 3", "3\n6\n");
    try expectOut(it, "def make { let base = 100; let f = fn [x] { $base + $x }; let base = 0; $f 1 }; make", "101\n");
    // Functions in records, called through a field.
    try expectOut(it, "let m = { double: (fn [x] { $x * 2 }) }; $m.double 4", "8\n");
    // A function remembers its source (a host may ship it elsewhere).
    try expectOut(it, "def twice [x] { $x * 2 }; type $twice", "function\n");
    try std.testing.expectEqualStrings("$x * 2", it.lookup("twice").?.func.src);
    try expectOut(it, "let g = fn {\n  $in | len\n}", "");
    try std.testing.expectEqualStrings("$in | len", it.lookup("g").?.func.src);
    try expectRuntime(it, "$m 1", "cannot call a record");
    try expectRuntime(it, "[1] | map 3", "map: f is 3, not function");
    // A $var stage that is not a call is still an expression.
    try expectOut(it, "let x = 3; $x * 2", "6\n");
    try expectOut(it, "$x", "3\n");
    try expectOut(it, "$x + 1 == 4 and $x > 0", "true\n");
}

test "match: patterns, destructuring, guards, exhaustiveness" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "match 2 { 1 => \"one\"; 2 => \"two\"; _ => \"many\" }", "two\n");
    try expectOut(it, "match [1, 2, 3] { [] => \"empty\"; [$h, ..$t] => { echo \"${h} then ${t}\" }; _ => \"not a list\" }", "1 then [2, 3]\n");
    // Lists and records are open shapes: only `_` (or a binder) covers them.
    try std.testing.expectError(Error.Syntax, it.run("match [1] { [] => \"e\"; [$h, ..] => $h }"));
    try expectOut(it, "match [1, 2, 3] { [$a, $b] => \"two\"; [$a, $b, $c] => \"three\"; _ => \"other\" }", "three\n");
    try expectOut(it, "match [1, 2, 3] { [1, ..] => \"starts with 1\"; _ => \"no\" }", "starts with 1\n");
    try expectOut(it, "match { name: sub, size: 0 } { { name: $n, size: 0 } => echo \"empty ${n}\"; _ => \"full\" }", "empty sub\n");
    try expectOut(it, "match (stat x) { { type } => $type; _ => \"untyped\" }", "dir\n");
    try expectOut(it, "match 7 { $n if $n > 5 => \"big\"; $n => \"small\" }", "big\n");
    try expectOut(it, "match 3 { $n if $n > 5 => \"big\"; $n => \"small\" }", "small\n");
    // An arm's body may be any one statement.
    try expectOut(it, "match 3 { $n => if $n > 2 { \"big\" } else { \"small\" } }", "big\n");
    try expectOut(it, "match dir { file => \"f\"; dir => \"d\"; _ => \"x\" }", "d\n");
    try expectOut(it, "match true { true => \"t\"; false => \"f\" }", "t\n");
    try expectOut(it, "match \"a b\" { \"a b\" => \"yes\"; _ => \"no\" }", "yes\n");
    // As an expression, and inside a function with a table subject.
    try expectOut(it, "let kind = match 0 { 0 => \"zero\"; _ => \"other\" }; $kind", "zero\n");
    try expectOut(it, "def first-name { match $in { [$r, ..] => $r.name; _ => \"null\" } }; ls | first-name", "hi.txt\n");
    // Nested patterns and multi-line arms.
    try expectOut(it,
        \\match { who: { name: moss } } {
        \\  { who: { name: $n } } => {
        \\    let greeting = "hi ${n}"
        \\    $greeting
        \\  }
        \\  _ => nobody
        \\}
    , "hi moss\n");
    // Exhaustiveness is checked when the match is parsed.
    try std.testing.expectError(Error.Syntax, it.run("match 1 { 1 => \"one\" }"));
    try std.testing.expectEqualStrings("match: not exhaustive — add a `_ =>` arm", it.err_msg);
    try std.testing.expectError(Error.Syntax, it.run("match 1 { $n if $n > 0 => \"pos\" }"));
    try std.testing.expectError(Error.Syntax, it.run("match (ok 1) { ok $v => $v }"));
    try std.testing.expectEqualStrings("match: not exhaustive — no `err _ =>` arm", it.err_msg);
    try std.testing.expectError(Error.Syntax, it.run("match true { true => \"t\" }"));
}

test "results: ok, err, ?, try, and match on them" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    // At the top an ok shows what it holds; inline (echo, str, a list) it says ok.
    try expectOut(it, "ok 1", "1\n");
    try expectOut(it, "echo (ok 1)", "ok 1\n");
    try expectOut(it, "[(ok 1), (err 2)]", "ok 1\nerr 2\n");
    try expectOut(it, "err \"boom\"", "err boom\n");
    try expectOut(it, "(ok 5)? + 1", "6\n");
    try expectOut(it, "match (int \"7\") { ok $n => $n * 2; err $e => -1 }", "14\n");
    try expectOut(it, "match (int x) { ok $n => $n * 2; err $e => -1 }", "-1\n");
    try expectOut(it, "match (int x) { ok $n => $n; err { code: $c } => $c; err $e => \"failed: ${e}\" }", "failed: not a number: x\n");
    // ? inside a function returns the err from that function.
    try expectOut(it, "def parse2 [a, b] { ok ((int $a)? + (int $b)?) }; echo (parse2 1 2)", "ok 3\n");
    try expectOut(it, "parse2 1 x", "err not a number: x\n");
    try expectOut(it, "def total { $in | map { (int $it)? } | reduce 0 { $acc + $it } }; [\"1\", \"2\"] | total", "3\n");
    // The pipeline form: `stage ?`.
    try expectOut(it, "int \"9\" ?", "9\n");
    try expectOut(it, "[\"4\"] | map { int $it ? }", "4\n");
    // At the top level an err has nowhere to go.
    try expectRuntime(it, "(int x)?", "unhandled err not a number: x");
    try expectRuntime(it, "5?", "?: needs a result, got a int");
    // try: a failing command becomes an err value; a good one an ok.
    try expectOut(it, "try { fails }", "err fails: as asked\n");
    try expectOut(it, "echo (try { 1 + 1 })", "ok 2\n");
    // A result passes through try as it is: no double wrapping.
    try expectOut(it, "echo (try { int x })", "err not a number: x\n");
    try expectOut(it, "echo (try (ok 4))", "ok 4\n");
    try expectOut(it, "try (fails)", "err fails: as asked\n");
    try expectOut(it, "match (try { fails }) { ok _ => \"fine\"; err $e => \"caught: ${e}\" }", "caught: fails: as asked\n");
    try expectOut(it, "try { (int x)? }", "err not a number: x\n");
    try expectRuntime(it, "ok 1 2", "ok: 1 argument(s) at most, got 2");
    try expectRuntime(it, "ok 1 | to-data", "to-data: a result is not data (functions, results, handles and bytes never are)");
}

test "use: a file is a module, its bindings a record" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "let math = (use lib/math.msh)", "");
    try expectOut(it, "$math.version", "2\n");
    try expectOut(it, "$math.double 21", "42\n");
    // Module functions find each other by name in the module's scope,
    // never in the session's.
    try expectOut(it, "$math.quad 2", "8\n");
    try expectOut(it, "$math.fact 5", "120\n");
    try expectRuntime(it, "double 2", "unknown command 'double'");
    try expectOut(it, "$math | keys", "version\ndouble\nquad\nfact\n");
    try expectOut(it, "[1, 2] | map $math.double", "2\n4\n");
    // The module's scope outlives the record that reached it.
    try expectOut(it, "let q = $math.quad; let math = 0; $q 3", "12\n");
    try expectRuntime(it, "use lib/none.msh", "use: lib/none.msh: not_found");
    try expectRuntime(it, "use lib/bad.msh", "unknown command 'frobnicate'");
    try expectRuntime(it, "use lib/self.msh", "use: modules nested too deep at lib/self.msh");
    // A bare name is a module in the store (the host's `module` command).
    try expectOut(it, "let m = (use math); $m.double 4", "8\n");
    try expectRuntime(it, "use nope", "use: nope: not_found");
}

test "the standard library: lib/msh/math.msh through use" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "let m = (use std-math); [3, 1, 2] | $m.sum", "6\n");
    // A function value as a stage is called with the input; alone it is the value.
    try expectOut(it, "$m.sum", "<fn sum []>\n");
    try expectOut(it, "let total = $m.sum; [1, 2] | $total", "3\n");
    try expectOut(it, "[1.5, 2.5] | $m.sum", "4.0\n");
    try expectOut(it, "[] | $m.sum", "0\n");
    try expectOut(it, "[4, 5] | $m.product", "20\n");
    try expectOut(it, "[3, 9, 2] | $m.max-of", "9\n");
    try expectOut(it, "[3, 9, 2] | $m.min-of", "2\n");
    try expectOut(it, "[1.0, 2.0, 6.0] | $m.mean", "3.0\n");
    try expectOut(it, "[1, 2] | $m.mean", "1.5\n");
    try expectOut(it, "[] | $m.mean", "0.0\n");
    try expectOut(it, "$m.clamp 15 0 10", "10\n");
    try expectOut(it, "$m.clamp (0 - 3) 0 10", "0\n");
}

test "floats and the numeric tower: a float promotes an int, two ints stay integer" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "1.5 + 2.25", "3.75\n");
    try expectOut(it, "3.0", "3.0\n");
    try expectOut(it, "2e3", "2000.0\n");
    try expectOut(it, "1.5kb", "1536.0\n");
    try expectOut(it, "-0.5 * 4.0", "-2.0\n");
    try expectOut(it, "7.0 / 2.0", "3.5\n");
    try expectOut(it, "1.0 / 3.0", "0.3333333333333333\n");
    try expectOut(it, "7.5 % 2.0", "1.5\n");
    try expectOut(it, "type 1.5", "float\n");
    try expectOut(it, "1.2.3", "1.2.3\n"); // a version, not a number
    // The numeric tower: a float on either side promotes the int, and
    // the result is float; two ints stay integer (division truncates).
    try expectOut(it, "1 + 1.5", "2.5\n");
    try expectOut(it, "2 * 1.5", "3.0\n");
    try expectOut(it, "1.5 + 1", "2.5\n");
    try expectOut(it, "7 / 2", "3\n"); // integer division for two ints
    try expectOut(it, "7 / 2.0", "3.5\n"); // a float makes it float division
    try expectOut(it, "10 % 3.0", "1.0\n");
    try expectOut(it, "type (1 + 1.5)", "float\n");
    try expectOut(it, "type (2 + 2)", "int\n");
    try expectRuntime(it, "1.0 / 0.0", "division by zero");
    try expectRuntime(it, "1 / 0", "division by zero");
    try expectRuntime(it, "1 + \"a\"", "cannot add a int and a string");
    // Comparisons cross the tower by value.
    try expectOut(it, "1.5 == 1", "false\n");
    try expectOut(it, "2 == 2.0", "true\n");
    try expectOut(it, "2 < 2.5 and 3.0 > 1", "true\n");
    try expectOut(it, "1.5 < 2.0 and 2.0 == 2.0", "true\n");
    // Conversions are commands with typed answers.
    try expectOut(it, "(float 2)? * 1.5", "3.0\n");
    try expectOut(it, "(int 2.9)?", "2\n");
    try expectOut(it, "(-2.9 | int)?", "-2\n");
    try expectOut(it, "float \"1e-3\"", "0.001\n");
    try expectOut(it, "echo (float x)", "err not a number: x\n");
    try expectOut(it, "echo (int 1e30)", "err not an int: 1e30\n");
    try expectOut(it, "[(round 2.5), (floor 2.5), (ceil 2.5), (round 3)]", "3.0\n2.0\n3.0\n3\n");
    try expectOut(it, "str 2.50", "2.5\n");
    // Data and JSON carry floats as floats.
    try expectOut(it, "[1.5, 0.25] | to-data", "[1.5, 0.25]\n");
    try expectOut(it, "{ x: 1e21, y: 3.0 } | to-data | from-data | get x", "1e21\n");
    try expectOut(it, "[1.5, 3.0] | to-json", "[1.5,3.0]\n");
    try expectOut(it, "\"{\\\"v\\\": 2.5}\" | from-json | get v | type", "float\n");
    try expectRuntime(it, "(1e308 * 10.0) | to-data", "to-data: a float is not data (functions, results, handles and bytes never are)");
}

test "shapes: annotations checked where they run, check at a boundary" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    // let
    try expectOut(it, "let n: int = 3; $n", "3\n");
    try expectRuntime(it, "let s: string = 5", "let: s is 5, not string");
    try expectOut(it, "let e: { name: string, size: int } = { name: a, size: 1, extra: true }; $e.extra", "true\n");
    try expectRuntime(it, "let e: { name: string, size: int } = { name: a, size: x }", "let: e.size is x, not int");
    try expectRuntime(it, "let e: { name: string } = { size: 1 }", "let: e has no field 'name'");
    try expectRuntime(it, "let l: [int] = [1, 2, x]", "let: l[2] is x, not int");
    try expectRuntime(it, "let k: dir | file = symlink", "let: k is symlink, not dir | file");
    try expectOut(it, "let o: int | nothing = null; $o == null", "true\n");
    try expectOut(it, "let f: float = 1.5; $f", "1.5\n");
    try expectOut(it, "let t: [{ name: string }] = (ls); $t | len", "3\n");
    try expectRuntime(it, "let t: [{ name: int }] = (ls)", "let: t[0].name is hi.txt, not int");
    try expectOut(it, "let r: ok int | err string = (int \"4\"); $r", "4\n");
    try expectRuntime(it, "let r: ok string = (int \"4\")", "let: r (ok) is 4, not string");
    try expectRuntime(it, "let r: err any = (int \"4\")", "let: r is ok 4, not err any");
    // Parameters and returns, checked at the call.
    try expectOut(it, "def twice [x: int] -> int { $x * 2 }; twice 21", "42\n");
    try expectRuntime(it, "twice a", "twice: x is a, not int");
    try expectRuntime(it, "def bad [x: int] -> string { $x }; bad 1", "bad: return is 1, not string");
    try expectOut(it, "def safe [t: string] -> ok int | err string { int $t }; safe \"4\"", "4\n");
    try expectOut(it, "echo (safe q)", "err not a number: q\n");
    try expectOut(it, "let truth = (fn [a: bool] { $a }); $truth true", "true\n");
    try expectOut(it, "def first-name [r: { name: string }] { $r.name }; first-name { name: bo, age: 3 }", "bo\n");
    // Shapes are values; `check` answers a result.
    try expectOut(it, "let S = shape { name: string, size: int }; type $S", "shape\n");
    try expectOut(it, "$S", "{ name: string, size: int }\n");
    try expectOut(it, "{ name: a, size: 1 } | check $S", "name: a\nsize: 1\n");
    try expectOut(it, "echo ({ name: a } | check $S)", "err it has no field 'size'\n");
    try expectOut(it, "echo (check 3 shape int)", "ok 3\n");
    try expectOut(it, "echo (5 | check shape (int | string))", "ok 5\n");
    try expectOut(it, "5 | check shape int | type", "result\n");
    try expectOut(it, "let T = shape [$S]; $T", "[{ name: string, size: int }]\n");
    try expectOut(it, "(ls | check $T)? | len", "3\n");
    try expectOut(it, "shape (ok int | err (string | nothing))", "ok int | err (string | nothing)\n");
    try expectOut(it, "shape handle socket", "handle socket\n");
    try expectOut(it, "echo ((open-sock 1) | check shape handle socket | type)", "result\n");
    try expectOut(it, "shape (\"two words\" | \"int\")", "\"two words\" | \"int\"\n");
    try expectRuntime(it, "let x: $nope = 1", "shape: unknown variable $nope");
    try expectRuntime(it, "let y = 1; let x: $y = 1", "shape: $y is a int, not a shape");
    try expectRuntime(it, "shape { a: int } | to-data", "to-data: a shape is not data (functions, results, handles and bytes never are)");
    // A shape in a closure resolves in the closure's scope.
    try expectOut(it, "def mk [] { let P = shape int; fn [x: $P] { $x } }; let g = (mk); $g 7", "7\n");
    try expectRuntime(it, "$g a", "fn: x is a, not int");
    // match with a shape: the subject must fit, the arms must cover it.
    try expectOut(it, "match dir: dir | file { dir => 1; file => 2 }", "1\n");
    try expectRuntime(it, "match dir: dir | file | symlink { dir => 1; file => 2 }", "match: the arms do not cover symlink");
    try expectRuntime(it, "match x: dir | file { dir => 1; file => 2 }", "match: subject is x, not dir | file");
    try expectOut(it, "match (int \"3\"): ok int | err string { ok $n => $n; err _ => 0 }", "3\n");
    try expectRuntime(it, "match (int \"3\"): result { ok _ => 1 }", "match: the arms do not cover err any");
    try expectRuntime(it, "match (int \"3\"): ok (int | nothing) | err string { ok $n if $n > 1 => $n; ok null => 0; err _ => 0 }", "match: the arms do not cover ok int");
    try expectRuntime(it, "match 5: int { 5 => a }", "match: the arms do not cover int");
    try expectOut(it, "match true: bool { true => 1; false => 0 }", "1\n");
    try expectRuntime(it, "match true: bool { true => 1 }", "match: the arms do not cover false");
    try expectOut(it, "match { name: a }: { name: string } { { name: $n } => $n }", "a\n");
    try expectRuntime(it, "match { name: dir }: { name: dir | file } { { name: dir } => 1 }", "match: the arms do not cover { name: dir | file }");
    try expectOut(it, "match { name: file }: { name: dir | file } { { name: dir } => 1; { name: file } => 2 }", "2\n");
    try expectOut(it, "match [1]: [int] { [..] => \"y\" }", "y\n");
    try expectRuntime(it, "match [1]: [int] { [$h, ..] => $h }", "match: the arms do not cover [int]");
    // Two fields: every combination must be covered.
    try expectRuntime(it, "match { a: dir, b: true }: { a: dir | file, b: bool } { { a: dir, b: true } => 1; { a: file } => 2 }", "match: the arms do not cover { a: dir | file, b: bool }");
    try expectOut(it, "match { a: dir, b: false }: { a: dir | file, b: bool } { { a: dir, b: true } => 1; { a: file } => 2; { b: false } => 3 }", "3\n");
    try expectOut(it, "let K = shape (dir | file); match file: $K { dir => 1; file => 2 }", "2\n");
    try expectOut(it, "def kind [t: dir | file] { match $t: dir | file { dir => \"d\"; file => \"f\" } }; kind file", "f\n");
}

test "signatures: a host command is checked at the boundary, both ways" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "stat x | get type", "dir\n");
    try expectRuntime(it, "stat 1", "stat: path is 1, not string");
    try expectRuntime(it, "stat", "stat: path expected");
    try expectRuntime(it, "stat a b", "stat: 1 argument(s) at most, got 2");
    try expectRuntime(it, "ls | stat x", "stat: takes no input, got a table");
    try expectOut(it, "ls | len", "3\n");
    try expectOut(it, "ls data | len", "3\n");
    try expectRuntime(it, "ls 1", "ls: path is 1, not string");
    // The host's own answer is checked too, and the blame is placed.
    try expectRuntime(it, "lies", "lies: answer is 1, not string (the host's slip, not yours)");
    // No signature: no check (the command is on its own).
    try expectRuntime(it, "fails 1 2 3", "fails: as asked");
    // `signature NAME` is a record of shape values.
    try expectOut(it, "(signature stat).returns", "{ type: file | dir, size: int }\n");
    try expectOut(it, "(signature ls).params | get name", "path\n");
    try expectOut(it, "(signature ls).params | get optional", "true\n");
    try expectOut(it, "(signature ls).returns", "[{ name: string, type: file | dir, size: int }]\n");
    try expectOut(it, "(signature open).returns", "ok string | err not_found\n");
    try expectOut(it, "(signature save).input", "any\n");
    try expectOut(it, "signature nope", "");
    // The builtins have signatures too, checked the same way.
    try expectOut(it, "(signature first).params | get name", "count\n");
    try expectOut(it, "(signature map).input", "list\n");
    try expectOut(it, "(signature int).returns", "ok int | err string\n");
    try expectRuntime(it, "first 1", "first: needs input (list)");
    try expectRuntime(it, "\"x\" | reverse", "reverse: input is x, not list");
    try expectRuntime(it, "range", "range: from expected");
    try expectRuntime(it, "[1] | reduce 0", "reduce: f expected");
    try expectRuntime(it, "[\"a\", 1] | join", "join: input[1] is 1, not string");
    try expectRuntime(it, "5 | to-bytes", "to-bytes: input is 5, not string | bytes | [int]");
    try expectOut(it, "(stat x | check (signature stat).returns)? | get size", "0\n");
    try expectOut(it, "let sh: shape = (signature ls).returns; (ls | check $sh)? | len", "3\n");
}

test "memory: boxes are counted exactly and released when unbound" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "let a = [1, 2, 3]", "");
    const box_a = it.session.?.find("a").?.box.?;
    try std.testing.expectEqual(@as(usize, 1), box_a.rc);
    // `let b = $a` shares the box; `let c = ($a | first 1)` copies.
    try expectOut(it, "let b = $a; let c = ($a | first 1)", "");
    try std.testing.expectEqual(@as(usize, 2), box_a.rc);
    try std.testing.expect(it.session.?.find("c").?.box.? != box_a);
    try expectOut(it, "let b = 0", "");
    try std.testing.expectEqual(@as(usize, 1), box_a.rc);
    try std.testing.expect(it.session.?.find("b").?.box == null); // scalars live inline
    // A function in a record: the record's box retains the closure's.
    try expectOut(it, "let f = fn { 1 }; let r = { f: $f }", "");
    const box_f = it.session.?.find("f").?.box.?;
    try std.testing.expectEqual(@as(usize, 2), box_f.rc);
    try expectOut(it, "let r = 0", "");
    it.reclaim(); // a statement's garbage waits for the statement's end — here, the next call
    try std.testing.expectEqual(@as(usize, 1), box_f.rc);
    // Closures hold their scope; a module scope dies with its last closure.
    try expectOut(it, "let m = (use lib/math.msh); let d = $m.double; let m = 0; $d 2", "4\n");
    try expectOut(it, "let d = 0", "");
    // Rebinding inside a loop over the old value: the box outlives the
    // statement, not the line (the leak check at deinit is the proof).
    try expectOut(it, "let big = (range 0 100); for x in $big { let big = [$x] }; $big", "99\n");
}

test "a function that calls itself without end is an error, not a fault" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "def depth [n] { if $n == 0 { 0 } else { 1 + (depth ($n - 1)) } }; depth 150", "150\n");
    // A function that never stops calling itself is an error at the
    // prompt, and the session goes on: it was a stack overflow, which
    // on moss is the shell's own fault and its end.
    it.limits.call_depth = 100;
    try expectRuntime(it, "def forever [n] { 1 + (forever ($n + 1)) }; forever 0", "forever: calls nested more than 100 deep");
    try expectOut(it, "depth 90", "90\n");
    try expectOut(it, "match (try { forever 0 }) { err $e => \"caught\"; ok _ => \"no\" }", "caught\n");
    // A host with a small stack bounds it by the stack: here, by an
    // address a little below where the test stands.
    it.limits.call_depth = 100_000;
    it.limits.stack_floor = @frameAddress() - (768 << 10);
    try std.testing.expectError(Error.Runtime, it.run("forever 0"));
    try std.testing.expect(std.mem.indexOf(u8, it.err_msg, "which is as deep as this program's stack goes") != null);
    try expectOut(it, "depth 5", "5\n");
    it.limits.stack_floor = 0;
}

test "calls that nest past the host's stack go on in pieces the host gives" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    if (!can_hop) return error.SkipZigTest;
    const Lent = struct {
        taken: usize = 0,
        given: usize = 0,
        out: usize = 0,
        most: usize = 0,
        fn take(ctx: *anyopaque, bytes: usize) ?[]align(16) u8 {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            const m = std.heap.page_allocator.alignedAlloc(u8, .@"16", bytes) catch return null;
            p.taken += 1;
            p.out += bytes;
            p.most = @max(p.most, p.out);
            return m;
        }
        fn give(ctx: *anyopaque, piece: []align(16) u8) void {
            const p: *@This() = @ptrCast(@alignCast(ctx));
            p.given += 1;
            p.out -= piece.len;
            std.heap.page_allocator.free(piece);
        }
    };
    var pieces = Lent{};
    it.host.stack = .{ .ctx = @ptrCast(&pieces), .take = Lent.take, .give = Lent.give };
    it.limits.call_depth = 1 << 20;
    // What is kept back is for whatever runs between one call and
    // the next, and in a build that does not optimize the verbs'
    // one function alone takes a great deal.
    it.limits.stack_reserve = 1 << 20;
    it.limits.stack_room = 1 << 30;
    // The host's own stack ends a little below here: a few levels.
    it.limits.stack_floor = @frameAddress() - (256 << 10);
    try expectOut(it, "def depth [n] { if $n == 0 { 0 } else { 1 + (depth ($n - 1)) } }; depth 5", "5\n");
    try std.testing.expectEqual(@as(usize, 0), pieces.taken);
    // Far deeper than that stack goes, and the answer comes back up
    // through every piece.
    try expectOut(it, "depth 4000", "4000\n");
    try std.testing.expect(pieces.taken > 1);
    // Each call that waits holds its frame in the line's memory, and
    // little else: under 500 bytes a level.
    try std.testing.expect(t.arena_state.queryCapacity() < 3 << 20);
    try std.testing.expectEqual(pieces.taken, pieces.given);
    try std.testing.expectEqual(@as(usize, 0), pieces.out);
    // Through a verb that calls a block that calls the function, and
    // with what is answered built on the way back up.
    try expectOut(it, "def down [n] { if $n == 0 { [] } else { [$n] | map { down ($it - 1) } | first } }; down 600 | len", "0\n");
    try expectOut(it, "def upto [n] { if $n == 0 { [] } else { (upto ($n - 1)) + [$n] } }; upto 1500 | len", "1500\n");
    // A recursion that goes down and up across the edge of a piece
    // many times asks the host for it once.
    const before = pieces.taken;
    try expectOut(it, "def fib [n] { if $n < 2 { $n } else { (fib ($n - 1)) + (fib ($n - 2)) } }; def at [d, n] { if $d == 0 { fib $n } else { 0 + (at ($d - 1) $n) } }; at 300 15", "610\n");
    try std.testing.expect(pieces.taken - before <= 16);
    // An error comes up through the pieces like an answer, a `try`
    // catches it, and every piece is given back.
    try expectRuntime(it, "def bad [n] { if $n == 0 { 1 / 0 } else { 1 + (bad ($n - 1)) } }; bad 3000", "division by zero");
    try expectOut(it, "match (try { bad 3000 }) { err $e => \"caught\"; ok _ => \"no\" }", "caught\n");
    try std.testing.expectEqual(@as(usize, 0), pieces.out);
    // Without end, it stops at what the host allows, in words.
    pieces.most = 0;
    it.limits.stack_room = 8 << 20;
    try std.testing.expectError(Error.Runtime, it.run("def forever [n] { 1 + (forever ($n + 1)) }; forever 0"));
    try std.testing.expect(std.mem.indexOf(u8, it.err_msg, "which is as deep as this host lets them go (8192 KB of stack beyond its own)") != null);
    try std.testing.expect(pieces.most <= 8 << 20);
    try std.testing.expectEqual(@as(usize, 0), pieces.out);
    it.limits.stack_room = 1 << 30;
    try expectOut(it, "depth 2000", "2000\n");
    try std.testing.expectEqual(pieces.taken, pieces.given);
    it.limits.stack_floor = 0;
    it.host.stack = null;
}

test "a function whose last act is a call does not nest" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    it.limits.loop_turns = null;
    it.limits.call_depth = 50;
    // Far past any depth, in the memory and the stack of one call.
    try expectOut(it, "def count [n, acc] { if $n == 0 { $acc } else { count ($n - 1) ($acc + 1) } }; count 300000 0", "300000\n");
    try std.testing.expect(t.arena_state.queryCapacity() < 256 << 10);
    // Through `match`, a block, the last stage of a pipeline, a value
    // that is a function, and two functions that call each other.
    try expectOut(it, "def down [n] { match $n { 0 => \"done\"; _ => { let m = $n - 1; down $m } } }; down 5000", "done\n");
    try expectOut(it, "def even [n] { if $n == 0 { true } else { odd ($n - 1) } }; def odd [n] { if $n == 0 { false } else { even ($n - 1) } }; [(even 10000), (odd 7)]", "true\ntrue\n");
    try expectOut(it, "def drain [] { if ($in | len) == 0 { \"empty\" } else { $in | first (($in | len) - 1) | drain } }; range 0 400 | eager | drain", "empty\n");
    try expectOut(it, "let step = fn [n, f] { if $n == 0 { \"end\" } else { $f ($n - 1) $f } }; $step 3000 $step", "end\n");
    // What it carries from call to call is kept, and what it let go
    // of is given back: a list built up, and a string.
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "def gather [n, acc] { if $n == 0 { $acc } else { gather ($n - 1) ($acc + [\"item ${n}\"]) } }; let all = (gather 2000 []); [($all | len), ($all | first), ($all | last)]", "2000\nitem 2000\nitem 1\n");
    try std.testing.expect(t.arena_state.queryCapacity() < 2 << 20);
    try expectOut(it, "def spell [n, s] { if $n == 0 { $s } else { spell ($n - 1) \"${s}x\" } }; spell 3000 \"\" | len", "3000\n");
    // Functions and handles made on the way go with the call that made
    // them, and the one carried along is kept.
    t.host.dropped = 0;
    try expectOut(it, "def chain [n, f] { if $n == 0 { $f 1 } else { let k = $n; let s = (open-sock $n); chain ($n - 1) (fn [x] { $x + $k }) } }; chain 50 (fn [x] { $x })", "2\n");
    try std.testing.expectEqual(@as(usize, 50), t.host.dropped);
    // A call that is not the last act still nests: its answer is used.
    try expectRuntime(it, "def sum [n] { if $n == 0 { 0 } else { $n + (sum ($n - 1)) } }; sum 100", "sum: calls nested more than 50 deep");
    try expectOut(it, "def tried [n] { if $n == 0 { 0 } else { try { tried ($n - 1) } } }; tried 100", "err tried: calls nested more than 50 deep\n");
    // A function that says what it answers has its answer checked, so
    // it waits for it.
    try expectRuntime(it, "def typed [n] -> int { if $n == 0 { 0 } else { typed ($n - 1) } }; typed 100", "typed: calls nested more than 50 deep");
    // One that never ends is a loop that never ends, bounded as one is.
    it.limits.loop_turns = 1000;
    try expectRuntime(it, "def forever [n] { forever ($n + 1) }; forever 0", "forever: more than 1000 calls one after another, each the last act of the one before (this host's limit on one loop; `limits` shows and changes it)");
    // An error deep in the chain says so, and `?` leaves from it.
    it.limits.loop_turns = null;
    try expectRuntime(it, "def until [n] { if $n == 0 { fails } else { until ($n - 1) } }; until 500", "fails: as asked");
    try expectOut(it, "def seek [n] { if $n == 0 { (err \"none\")? } else { seek ($n - 1) } }; match (seek 500) { err $e => $e; ok _ => \"found\" }", "none\n");
}

test "a function that remembers a function is released with the session" {
    var t: TestState = undefined;
    t.start();
    defer t.stop(); // the leak check is the assertion
    const it = &t.it;
    try expectOut(it, "let inc = fn [x] { $x + 1 }; def twice [f] { fn [x] { $f ($f $x) } }; let add2 = (twice $inc); $add2 5", "7\n");
    // One made only to be remembered, and one remembered twice over.
    try expectOut(it, "let add4 = (twice (twice (fn [x] { $x + 1 }))); $add4 5", "9\n");
    try expectOut(it, "let pair = { a: (twice $inc), b: [(twice $add2)] }; $pair.b.0 0", "4\n");
}

test "calls reuse frames: ten thousand block calls cost one frame's worth" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    it.frames_made = 0;
    try expectOut(it, "range 0 10000 | map { $it * 2 } | reduce 0 { $acc + $it }", "99990000\n");
    // Two verbs, each one frame reused ten thousand times.
    try std.testing.expect(it.frames_made <= 2);
    it.frames_made = 0;
    try expectOut(it, "def depth [n] { if $n == 0 { 0 } else { 1 + (depth ($n - 1)) } }; depth 50", "50\n");
    try std.testing.expectEqual(@as(usize, 51), it.frames_made); // nesting costs frames; repetition does not
}

test "handles: a host capability as a value, dropped at the last use" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    // Unbound: dropped when the statement ends.
    try expectOut(it, "open-sock 7", "<socket 7>\n");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 1), t.host.dropped);
    try std.testing.expectEqual(@as(u64, 7), t.host.last_dropped);
    // Bound: kept while any name or value holds it, then dropped once.
    try expectOut(it, "let s = (open-sock 8); type $s", "socket\n");
    try expectOut(it, "let r = { sock: $s }; let s = 0", "");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 1), t.host.dropped);
    try expectOut(it, "let r = 0", "");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 2), t.host.dropped);
    try std.testing.expectEqual(@as(u64, 8), t.host.last_dropped);
    // Closed by the host: no drop afterwards.
    try expectOut(it, "let c = (open-sock 9); close-sock $c; $c", "<socket 9 closed>\n");
    try expectOut(it, "let c = 0", "");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 1), t.host.closed);
    try std.testing.expectEqual(@as(usize, 2), t.host.dropped);
    // A handle in a closure's capture lives with the closure.
    try expectOut(it, "def keep [h] { fn { $h } }; let k = (keep (open-sock 10)); $k", "<fn fn []>\n");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 2), t.host.dropped);
    try expectOut(it, "let k = 0", "");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 3), t.host.dropped);
    try expectRuntime(it, "open-sock 1 | to-data", "to-data: a socket is not data (functions, results, handles and bytes never are)");
}

test "to-data / from-data round-trip through the strict parser" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "ls | to-data | from-data | where size > 1kb | get name", "big.bin\n");
    try expectOut(it, "[1, \"two words\", true, null] | to-data", "[1, \"two words\", true, null]\n");
    try expectOut(it, "{ a: \"x:y\", b: [1] } | to-data | from-data | get a", "x:y\n");
    try expectOut(it, "\"a\\\"b\" | to-data | from-data", "a\"b\n");
    try expectOut(it, "ls | to-data | from-data | len", "3\n");
    try expectOut(it, "[\"fn\", \"match\", \"_\", \"ok\"] | to-data", "[\"fn\", \"match\", \"_\", ok]\n");
}

test "json: to-json and from-json, tables included" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "{ a: [1, two, true, null], b: { c: \"x\" } } | to-json", "{\"a\":[1,\"two\",true,null],\"b\":{\"c\":\"x\"}}\n");
    try expectOut(it, "ls | to-json", "[{\"name\":\"hi.txt\",\"type\":\"file\",\"size\":27},{\"name\":\"big.bin\",\"type\":\"file\",\"size\":8192},{\"name\":\"sub\",\"type\":\"dir\",\"size\":0}]\n");
    try expectOut(it, "ls | to-json | from-json | where size > 1kb | get name", "big.bin\n");
    try expectOut(it, "\"{\\\"k\\\": [1, 2]}\" | from-json | get k | len", "2\n");
    try expectOut(it, "\"[1.5, 2e3]\" | from-json | to-json", "[1.5,2000.0]\n");
    try expectRuntime(it, "\"nope\" | from-json", "from-json: not JSON");
    try expectRuntime(it, "(fn { 1 }) | to-json", "to-json: a function is not data (functions, results, handles and bytes never are)");
}

test "scripts render every statement's value" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    var out: std.ArrayList(u8) = .empty;
    const last = try it.evalScript("echo one\nlet x = 2\n$x\ndef f { 3 }\nf", &out);
    try std.testing.expectEqual(@as(i64, 3), last.int);
    try std.testing.expectEqualStrings("one\n2\n3\n", out.items);
}

test "records render as key: value lines; tables align" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "stat data", "type: dir\nsize: 0\n");
    try expectOut(it, "echo a b 3", "a b 3\n");
}

test "toValue takes string literals and arrays as strings and lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try toValue(a, .{ .empty = "", .text = "abc", .nums = [_]i64{ 1, 2 } });
    try std.testing.expectEqualStrings("", v.record.get("empty").?.str);
    try std.testing.expectEqualStrings("abc", v.record.get("text").?.str);
    const nums = v.record.get("nums").?;
    try std.testing.expect(nums == .list);
    try std.testing.expectEqual(@as(i64, 2), nums.list[1].int);
}

test "nothing is the absent value in code, as null is in data" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "match null { nothing => \"absent\"; $x => \"present\" }", "absent\n");
    try expectOut(it, "match 1 { nothing => \"absent\"; $x => \"present\" }", "present\n");
    try expectOut(it, "match nothing { null => \"absent\"; _ => \"present\" }", "absent\n");
    try expectOut(it, "(nothing == null)", "true\n");
}

test "merge lays changes over a record, keeping its key order" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "{ a: 1, b: 2 } | merge { b: 3, c: 4 } | to-data", "{a: 1, b: 3, c: 4}\n");
    try expectOut(it, "{ a: 1, b: 2 } | merge { a: 1 } | to-data", "{a: 1, b: 2}\n");
}

test "lists and tables add: a view puts literal children beside mapped ones" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "let rows = ([{ a: 1 }, { a: 2 }] | map { $it }); (type $rows)", "table\n");
    try expectOut(it, "([{ a: 0 }] + $rows + [{ a: 3 }]) | map { $it.a }", "0\n1\n2\n3\n");
    try expectOut(it, "(type ($rows + $rows))", "list\n");
    try expectRuntime(it, "$rows + 1", "cannot add a table and a int");
}

test "if is a value wherever a value can be written" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "let x = if 3 > 2 { \"big\" } else { \"small\" }; $x", "big\n");
    try expectOut(it, "let y = if 1 > 2 { 1 } else if 2 > 1 { 2 } else { 3 }; $y", "2\n");
    try expectOut(it, "(if true { 1 } else { 2 }) + 10", "11\n");
    try expectOut(it, "echo (if false { \"a\" } else { \"b\" })", "b\n");
    try expectOut(it, "[1, 2, 3] | map { if $it > 1 { \"many\" } else { \"one\" } }", "one\nmany\nmany\n");
    try expectOut(it, "{ size: (if 4kb > 1kb { \"big\" } else { \"small\" }) }.size", "big\n");
    // No branch taken: nothing.
    try expectOut(it, "let z = if false { 1 }; $z == null", "true\n");
    // Still a statement, with the value it always had.
    try expectOut(it, "if true { \"yes\" }", "yes\n");
    try expectOut(it, "def sign [n] { if $n < 0 { \"neg\" } else { \"pos\" } }; sign 3", "pos\n");
    try expectRuntime(it, "let w = if 1 { 2 } else { 3 }", "if: condition is a int, not a bool");
    // A closure made in a branch sees the function's locals.
    try expectOut(it, "def mk [n] { let f = if $n > 0 { fn [x] { $x + $n } } else { fn [x] { $x } }; $f }; let g = (mk 5); $g 1", "6\n");
}

test "a string takes a variable in braces, and only in braces" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "let who = moss; \"hi ${who}!\"", "hi moss!\n");
    try expectOut(it, "let f = { name: notes, size: 27, at: { dir: home } }; \"${f.name} is ${f.size} bytes in ${f.at.dir}\"", "notes is 27 bytes in home\n");
    try expectOut(it, "let l = [a, b]; \"first ${l.0}, then ${l.1}.\"", "first a, then b.\n");
    try expectOut(it, "let rows = [{ n: 1 }, { n: 2 }]; \"${rows.1.n}\"", "2\n");
    // The braces end the name: what follows is the string's own, with
    // no rule about dots or hyphens to remember.
    try expectOut(it, "let name = notes; \"${name}.txt ${name}-old ${name}_2\"", "notes.txt notes-old notes_2\n");
    try expectOut(it, "let n = 3; \"v${n}.5\"", "v3.5\n");
    try expectOut(it, "let max-size = 9; let r = { max-of: 3 }; \"${max-size} ${r.max-of}\"", "9 3\n");
    // Inside them every part after the name is a field, as outside.
    try expectRuntime(it, "\"${name.txt}\"", "cannot take .txt of a string");
    try expectRuntime(it, "\"${f.nope}\"", "no field 'nope'");
    try expectRuntime(it, "\"${l.9}\"", "index 9 out of range");
    try expectRuntime(it, "\"${gone.x}\"", "unknown variable $gone");
    // A bare `$name` in a string is refused, saying what to write; a
    // `$` that begins no name is a dollar sign.
    try expectSyntax(it, "\"hi $who\"", "in a string a variable is written ${who}; for a dollar sign, \\$");
    try expectSyntax(it, "\"hi $f.name\"", "in a string a variable is written ${f}; for a dollar sign, \\$");
    try expectOut(it, "\"costs $5, or \\$who, or \\${who}\"", "costs $5, or $who, or ${who}\n");
    try expectSyntax(it, "\"${who\"", "in a string, `${` needs its `}`");
    try expectSyntax(it, "\"${1 + 1}\"", "in a string, `${...}` holds a variable's name and its fields (${name}, ${name.field}), not '1 + 1'");
    try expectSyntax(it, "\"${}\"", "in a string, `${...}` holds a variable's name and its fields (${name}, ${name.field}), not ''");
    // In a closure the variable is captured by its name, not its path.
    try expectOut(it, "def mk [r] { fn { \"${r.name}!\" } }; let g = (mk { name: moss }); 0 | $g", "moss!\n");
    try expectOut(it, "def show [r] { let f = fn [x] { \"${r.name} ${x}\" }; $f 1 }; show { name: moss }", "moss 1\n");
}

test "a name may have a hyphen, and an operator stands free" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    // A variable is named as a command or a field is.
    try expectOut(it, "let a = 5; let a-2 = 70; let first-arg = 1; $a-2 + $first-arg", "71\n");
    try expectOut(it, "def area [box-w, box-h] { $box-w * $box-h }; area 3 4", "12\n");
    try expectOut(it, "for each-one in [1, 2] { let last-seen = $each-one }; $last-seen", "2\n");
    try expectOut(it, "match { max-of: 3 } { { max-of } => $max-of; _ => 0 }", "3\n");
    try expectOut(it, "match [1, 2] { [$the-head, ..$the-rest] => $the-rest; _ => [] }", "2\n");
    // Subtraction has a space on each side.
    try expectOut(it, "$a - 2", "3\n");
    try expectRuntime(it, "$a-1", "unknown variable $a-1 (to subtract from $a, put a space on each side of the `-`)");
    try expectRuntime(it, "let b = $a-1", "unknown variable $a-1 (to subtract from $a, put a space on each side of the `-`)");
    try expectRuntime(it, "$zz-1", "unknown variable $zz-1");
    // And so has every other operator: none of these is a guess.
    for ([_][]const u8{ "+", "*", "/", "%" }) |op| {
        var buf: [96]u8 = undefined;
        var msg: [96]u8 = undefined;
        const want = try std.fmt.bufPrint(&msg, "`{s}` needs a space on each side to be an operator: a {s} b", .{ op, op });
        try expectSyntax(it, try std.fmt.bufPrint(&buf, "$a{s}2", .{op}), want);
        try expectSyntax(it, try std.fmt.bufPrint(&buf, "let b = $a {s}2", .{op}), want);
        try expectSyntax(it, try std.fmt.bufPrint(&buf, "let b = $a{s} 2", .{op}), want);
        try expectSyntax(it, try std.fmt.bufPrint(&buf, "let b = (1){s}(2)", .{op}), want);
    }
    try expectSyntax(it, "$a-$a", "`-` needs a space on each side to be an operator: a - b");
    try expectSyntax(it, "let b = (1)-2", "`-` needs a space on each side to be an operator: a - b");
    try expectSyntax(it, "let b = $a- 2", "`-` needs a space on each side to be an operator: a - b");
    for ([_][]const u8{ "==", "!=", "<", "<=", ">", ">=" }) |op| {
        var buf: [96]u8 = undefined;
        var msg: [96]u8 = undefined;
        const want = try std.fmt.bufPrint(&msg, "`{s}` needs a space on each side to be an operator: a {s} b", .{ op, op });
        try expectSyntax(it, try std.fmt.bufPrint(&buf, "$a{s}2", .{op}), want);
        try expectSyntax(it, try std.fmt.bufPrint(&buf, "if $a {s}2 {{ 1 }}", .{op}), want);
        try expectSyntax(it, try std.fmt.bufPrint(&buf, "[1, 2] | where $it{s} 1", .{op}), want);
    }
    try expectOut(it, "$a > 2", "true\n");
    try expectOut(it, "[1, 2, 3] | where $it >= 2 | len", "2\n");
    // A value followed by another is not a sum of them. It was two
    // statements, and showed the second.
    try expectSyntax(it, "let b = $a -1", "the statement has ended and something follows it; put a `;` or an operator between them");
    try expectSyntax(it, "let b = 1 2", "the statement has ended and something follows it; put a `;` or an operator between them");
    try expectRuntime(it, "$a -1", "cannot call a int: a value followed by more is a call of it with arguments (for arithmetic, put a space on each side of the operator)");
    // A word is still a word: dates and ranges need no quotes.
    try expectOut(it, "echo 2026-12-08 10-20 a/b 2*3", "2026-12-08 10-20 a/b 2*3\n");
}

test "a minus sign hard against a value is its negative" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "let a = 5; -$a", "-5\n");
    try expectOut(it, "-(1 + 2)", "-3\n");
    try expectOut(it, "let b = -$a * 2; $b", "-10\n");
    try expectOut(it, "$a - -$a", "10\n");
    try expectOut(it, "$a - -2", "7\n");
    try expectOut(it, "let r = { n: 2.5 }; -$r.n", "-2.5\n");
    try expectOut(it, "[1, -$a, -(2)]", "1\n-5\n-2\n");
    try expectOut(it, "if -$a < 0 { \"below\" }", "below\n");
    // As an argument too, like a negative number.
    try expectOut(it, "round -$r.n", "-3.0\n");
    try expectOut(it, "echo -$a -(1) -x --flag", "-5 -1 -x --flag\n");
    try expectOut(it, "[-$a, 3] | first", "-5\n");
    // It is not subtraction, and a lone `-` is not negation.
    try expectSyntax(it, "let c = $a -$a", "`-` needs a space on each side to subtract: a - b (`-$x` is the negative of $x)");
    try expectSyntax(it, "let c = - $a", "expression expected");
    try expectRuntime(it, "-\"text\"", "unknown command '-'");
}

test "first and last: the item or nothing with no count, a list with one" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "([10, 20, 30] | first) + 1", "11\n");
    try expectOut(it, "([10, 20, 30] | last) + 1", "31\n");
    try expectOut(it, "type ([10, 20] | first)", "int\n");
    try expectOut(it, "([] | first) == null", "true\n");
    try expectOut(it, "([] | last) == null", "true\n");
    try expectOut(it, "match ([] | first) { nothing => \"none\"; $x => $x }", "none\n");
    try expectOut(it, "type ([10, 20] | first 1)", "list\n");
    try expectOut(it, "[] | first 2 | len", "0\n");
    try expectOut(it, "(ls | first).name", "hi.txt\n");
    try expectOut(it, "type (ls | first)", "record\n");
    try expectOut(it, "type (ls | first 1)", "table\n");
    try expectOut(it, "(ls | last).name", "sub\n");
}

test "a negative number is a number as an argument too" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "round -2.5", "-3.0\n");
    try expectOut(it, "[(floor -2.5), (ceil -2.5)]", "-3.0\n-2.0\n");
    try expectOut(it, "echo -5 -1.5", "-5 -1.5\n");
    try expectOut(it, "type -5", "int\n");
    try expectOut(it, "str -7", "-7\n");
    try expectOut(it, "def neg [n] { $n * 2 }; neg -4", "-8\n");
    // A flag is still a word, and so is a dash on its own.
    try expectOut(it, "ls | sort-by size --desc | first 1 | get name", "big.bin\n");
    try expectOut(it, "echo -x --long -", "-x --long -\n");
    try expectOut(it, "3 - 5", "-2\n");
    try expectOut(it, "let x = 3; $x - 1", "2\n");
}

test "ints that do not fit are errors, never wrapped" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectRuntime(it, "9223372036854775807 + 1", int_too_big);
    try expectRuntime(it, "(0 - 9223372036854775807) - 2", int_too_big);
    try expectRuntime(it, "9223372036854775807 * 2", int_too_big);
    try expectRuntime(it, "let least = (0 - 9223372036854775807) - 1; $least / -1", int_too_big);
    try expectRuntime(it, "let least = (0 - 9223372036854775807) - 1; 0 - $least", int_too_big);
    try expectOut(it, "let least = (0 - 9223372036854775807) - 1; $least % -1", "0\n");
    try expectOut(it, "9223372036854775806 + 1", "9223372036854775807\n");
}

test "a list of like records written out is sorted, selected from and read by column as a table" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "let fs = [{ name: a, size: 2 }, { name: b, size: 1 }]; $fs | sort-by size | get name", "b\na\n");
    try expectOut(it, "$fs | select name", "name\n----\na\nb\n");
    try expectOut(it, "$fs | keys", "name\nsize\n");
    try expectOut(it, "$fs | get size", "2\n1\n");
    try expectOut(it, "$fs", "name  size\n----  ----\na     2\nb     1\n");
    try expectOut(it, "type $fs", "list\n");
    // Records that differ are not a table, and say so; they do not end the program.
    try expectRuntime(it, "[{ a: 1 }, { b: 2 }] | sort-by a", "sort-by: input is a list whose items are not records of one shape");
    try expectRuntime(it, "[{ a: 1 }, { b: 2 }] | select a", "select: input is a list whose items are not records of one shape");
    try expectRuntime(it, "[{ a: 1 }, { b: 2 }] | keys", "keys: input is a list whose items are not records of one shape");
    try expectOut(it, "[{ a: 1 }, { b: 2 }]", "{a: 1}\n{b: 2}\n");
}

test "sort, uniq and group-by" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "[3, 1, 2] | sort", "1\n2\n3\n");
    try expectOut(it, "[b, a, c] | sort --desc", "c\nb\na\n");
    try expectOut(it, "[2, 1.5, 1] | sort", "1\n1.5\n2\n");
    try expectOut(it, "[] | sort | len", "0\n");
    try expectRuntime(it, "[1, a] | sort", "sort: the list holds a int and a string, which have no order");
    try expectRuntime(it, "[{ a: 1 }] | sort", "sort: records have no order of their own; sort-by COLUMN sorts them by a field");
    try expectRuntime(it, "[1, 2] | sort --asc", "sort: argument is \"--asc\", not \"--desc\"");
    try expectOut(it, "[1, 2, 1, 3, 2] | uniq", "1\n2\n3\n");
    try expectOut(it, "[1, 1.0, [1], [1]] | uniq | len", "2\n");
    try expectOut(it, "[{ a: 1 }, { a: 1 }, { a: 2 }] | uniq | get a", "1\n2\n");
    try expectOut(it, "let fs = [{ n: a, k: file, s: 1 }, { n: b, k: dir, s: 0 }, { n: c, k: file, s: 5 }]; $fs | group-by k | select k count", "k     count\n----  -----\nfile  2\ndir   1\n");
    try expectOut(it, "($fs | group-by k).0.rows | get n", "a\nc\n");
    try expectOut(it, "type ($fs | group-by k)", "table\n");
    try expectRuntime(it, "$fs | group-by nope", "group-by: no column 'nope'");
    try expectRuntime(it, "[{ count: 1 }] | group-by count", "group-by: a column called 'count' would be hidden by the answer's own `count`");
}

test "what comes down the pipe is $in for the stage it comes to" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "5 | $in + 1", "6\n");
    try expectOut(it, "5 | match $in { 5 => \"five\"; _ => \"other\" }", "five\n");
    try expectOut(it, "[1, 2, 3] | if ($in | len) > 2 { \"many\" } else { \"few\" }", "many\n");
    try expectOut(it, "\"ab\" | \"${in}!\"", "ab!\n");
    try expectOut(it, "5 | $in * 2 | $in + 1", "11\n");
    try expectOut(it, "5 | { a: $in } | $in.a", "5\n");
    try expectOut(it, "let k = (9 | $in - 1); $k", "8\n");
    // A stage that does not ask is its own value, as before.
    try expectOut(it, "5 | 7", "7\n");
    // It is the stage's, and gone after it.
    try expectRuntime(it, "$in", "unknown variable $in");
    try expectRuntime(it, "5 | $in; $in", "unknown variable $in");
    // A function's own input is its own: the caller's stage is not seen
    // inside it, and inside it a later stage has the earlier one's.
    try expectOut(it, "def mine { $in } ; 5 | [(mine)] | len", "1\n");
    try expectOut(it, "def seen { ($in) == null }; 5 | [(seen)] | first", "true\n");
    try expectOut(it, "def bump { $in | $in + 1 }; 10 | bump", "11\n");
    try expectOut(it, "def twice { $in * 2 }; 5 | $in + 1 | twice", "12\n");
    // A function made in such a stage remembers it.
    try expectOut(it, "let add = (5 | fn [x] { $x + $in }); 0 | $add 1", "1\n");
    // A command's arguments are worked out in the stage, and see it.
    try expectOut(it, "5 | echo got $in", "got 5\n");
    try expectOut(it, "def pair [a] { [$in, $a] }; 5 | pair $in", "5\n5\n");
    try expectOut(it, "[3, 4] | $in.1", "4\n");
    // A block is a function: its `$in` is its own.
    try expectOut(it, "[1, 2] | map { ($in) == null }", "true\ntrue\n");
}

test "take-while, skip-while and collect: stopping early without a break" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "[1, 2, 5, 1] | take-while { $it < 3 }", "1\n2\n");
    try expectOut(it, "[1, 2, 5, 1] | skip-while { $it < 3 }", "5\n1\n");
    try expectOut(it, "[5, 1] | take-while { $it < 3 } | len", "0\n");
    try expectOut(it, "[] | skip-while { $it < 3 } | len", "0\n");
    try expectOut(it, "[{ n: 1 }, { n: 9 }, { n: 2 }] | take-while { $it.n < 5 } | get n", "1\n");
    try expectRuntime(it, "[1] | take-while { $it }", "take-while: condition is a int, not a bool");
    // The function is not asked about what comes after the stop.
    try expectOut(it, "[1, 5, x] | take-while { $it < 3 }", "1\n");
    try expectOut(it, "echo ([\"1\", \"2\"] | map { int $it } | collect)", "ok [1, 2]\n");
    try expectOut(it, "echo ([\"1\", \"x\", \"y\"] | map { int $it } | collect)", "err not a number: x\n");
    try expectOut(it, "echo ([] | collect)", "ok []\n");
    try expectOut(it, "def all-ints [xs] { ok (($xs | map { int $it } | collect)? | reduce 0 { $acc + $it }) }; echo (all-ints [\"1\", \"2\"]) (all-ints [\"1\", \"x\"])", "ok 3 err not a number: x\n");
    try expectRuntime(it, "[(ok 1), 2] | collect", "collect: item 1 is a int, not a result");
    // The words another language would have are not this one's.
    try expectRuntime(it, "for x in [1] { break }", "unknown command 'break'");
    try expectRuntime(it, "def f { return 1 }; f", "unknown command 'return'");
}

test "limits are the host's, and a host can say stop" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    it.limits = .{ .loop_turns = 50, .list_items = 100 };
    try expectRuntime(it, "let n = 0; while true { let n = $n + 1 }", "while: more than 50 turns (this host's limit on one loop; `limits` shows and changes it)");
    try expectOut(it, "$n", "50\n");
    try expectRuntime(it, "for x in (range 0 60) { $x }", "for: more than 50 turns (this host's limit on one loop; `limits` shows and changes it)");
    try expectRuntime(it, "range 0 101", "a list of more than 100 items was asked for whole (this host's limit; `limits` shows and changes it)");
    try expectOut(it, "range 0 100000 | filter { $it > 99997 }", "99998\n99999\n");
    try expectRuntime(it, "range 3 0", "range: from 3 to 0 is backwards");
    // No bound: a program's loop runs as long as it runs.
    it.limits.loop_turns = null;
    it.limits.list_items = 1_000_000;
    try expectOut(it, "let n = 0; while $n < 250000 { let n = $n + 1 }; $n", "250000\n");
    // A host that says stop ends the line, whatever is around it.
    const Stop = struct {
        var asked: usize = 0;
        fn after3(_: *anyopaque) bool {
            asked += 1;
            return asked >= 3;
        }
    };
    it.host.interrupted = Stop.after3;
    try expectRuntime(it, "let n = 0; match (try { while true { let n = $n + 1 } }) { err _ => \"caught\"; ok _ => \"done\" }", "interrupted");
    try std.testing.expect(Stop.asked == 3);
    // The session goes on, and the next line starts clean.
    it.host.interrupted = null;
    try expectOut(it, "($n > 0) and ($n < 100000)", "true\n");
}

test "what was quietly wrong says so" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    // One field of a name, one parameter of a name.
    try expectSyntax(it, "{ a: 1, b: 2, a: 3 }", "record: `a:` given twice");
    try expectRuntime(it, "\"{ a: 1, a: 2 }\" | from-data", "from-data: record: `a:` given twice");
    try expectSyntax(it, "def f [a, b, a] { $a }", "def: parameter `a` given twice");
    try expectSyntax(it, "fn [x: int, x] { $x }", "fn: parameter `x` given twice");
    // A function the language would never call.
    for ([_][]const u8{ "let", "def", "if", "for", "while", "match", "try", "fn", "not", "true", "null", "shape" }) |kw| {
        var buf: [64]u8 = undefined;
        var msg: [96]u8 = undefined;
        try expectSyntax(it, try std.fmt.bufPrint(&buf, "def {s} [x] {{ $x }}", .{kw}), try std.fmt.bufPrint(&msg, "def: `{s}` is the language's own word and cannot name a function", .{kw}));
    }
    try expectOut(it, "def else-wise [x] { $x }; else-wise 1", "1\n");
    // A count is how many.
    try expectRuntime(it, "[1, 2] | first -1", "first: count is -1; it is how many to take, 0 or more");
    try expectRuntime(it, "[1, 2] | last -3", "last: count is -3; it is how many to take, 0 or more");
    try expectOut(it, "[1, 2] | first 0 | len", "0\n");
    // The pipe or an argument, not both.
    try expectRuntime(it, "\"x\" | len 3", "len: its value comes down the pipe or as an argument, not both");
    try expectRuntime(it, "5 | str 6", "str: its value comes down the pipe or as an argument, not both");
    try expectOut(it, "len [1, 2, 3]", "3\n");
    try expectOut(it, "def size-of [v] { len $v }; [9] | size-of [1, 2]", "2\n");
    try expectOut(it, "[[1, 2], [3]] | map { len $it }", "2\n1\n");
    // No order, no sort.
    try expectRuntime(it, "[{ n: 2 }, { n: a }] | sort-by n", "sort-by: column 'n' holds a int and a string, which have no order");
    try expectOut(it, "[{ n: 2 }, { n: 1.5 }] | sort-by n | get n", "1.5\n2\n");
    // One item to a line, whatever it is.
    try expectOut(it, "[1, [2, 3], { a: 1 }]", "1\n[2, 3]\n{a: 1}\n");
    try expectOut(it, "[[1, 2], [3, 4]]", "[1, 2]\n[3, 4]\n");
    // A loop has no value.
    try expectOut(it, "for x in [1, 2] { $x }", "");
    try expectOut(it, "let n = 0; while $n < 2 { let n = $n + 1 }", "");
    try expectOut(it, "def last-of [xs] { for x in $xs { $x } }; (last-of [1, 2]) == null", "true\n");
}

/// The host the documentation's examples run on: the language alone,
/// the exact numbers' commands (lib/mshexact.zig, which every host
/// has), and the one standard module they `use`.
const DocHost = struct {
    const mshexact = @import("mshexact.zig");
    fn signature(_: *anyopaque, name: []const u8) ?Signature {
        return mshexact.signature(name);
    }

    fn call(_: *anyopaque, it: *Interp, name: []const u8, args: []const Value, input: ?Value) Error!?Value {
        if (try mshexact.call(it, name, args, input)) |v| return v;
        if (std.mem.eql(u8, name, "module") and args.len == 1 and args[0] == .str) {
            if (std.mem.eql(u8, args[0].str, "math")) return try it.mkResult(true, .{ .str = @embedFile("msh/math.msh") });
            return try it.mkResult(false, .{ .str = "not_found" });
        }
        return null;
    }
};

test "the documentation's examples say what the language does" {
    // In docs/*.md, a fenced `msh` block with lines that begin "> " is a
    // transcript: each such line is typed, and the lines under it are
    // what must be shown (an error as "error: " and its message). One
    // session a page, top to bottom, as a reader would type it.
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var ran: usize = 0;
    var wrong: usize = 0;
    for ([_][]const u8{ "docs", "docs/commands" }) |folder| {
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return error.SkipZigTest;
        defer dir.close(io);
        var walk = dir.iterate();
        while (try walk.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
            const src = try dir.readFileAlloc(io, entry.name, gpa, .limited(4 << 20));
            defer gpa.free(src);
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            var ctx: u8 = 0;
            var it = Interp.init(arena_state.allocator(), gpa, .{ .ctx = @ptrCast(&ctx), .call = DocHost.call, .signature = DocHost.signature });
            defer it.deinit();

            var lines = std.mem.splitScalar(u8, src, '\n');
            var in_block = false;
            var typed: ?[]const u8 = null;
            var want: std.ArrayList(u8) = .empty;
            defer want.deinit(gpa);
            while (true) {
                const next = lines.next();
                const line = next orelse "```";
                const fence = std.mem.startsWith(u8, line, "```");
                const starts = in_block and std.mem.startsWith(u8, line, "> ");
                // The one before is complete when another is typed or the block ends.
                if (typed != null and (starts or fence)) {
                    var got: std.ArrayList(u8) = .empty;
                    defer got.deinit(gpa);
                    if (it.run(typed.?)) |_| {
                        try got.appendSlice(gpa, it.out.items);
                    } else |e| switch (e) {
                        error.OutOfMemory => return e,
                        else => {
                            try got.appendSlice(gpa, "error: ");
                            try got.appendSlice(gpa, it.err_msg);
                            try got.append(gpa, '\n');
                        },
                    }
                    ran += 1;
                    if (!std.mem.eql(u8, got.items, want.items)) {
                        wrong += 1;
                        std.debug.print("{s}/{s}: `{s}`\n  the page says:\n{s}  the language says:\n{s}", .{ folder, entry.name, typed.?, want.items, got.items });
                    }
                    typed = null;
                }
                if (fence) {
                    in_block = !in_block and std.mem.eql(u8, std.mem.trim(u8, line, " "), "```msh") and next != null;
                } else if (starts) {
                    typed = line[2..];
                    want.clearRetainingCapacity();
                } else if (typed != null) {
                    try want.appendSlice(gpa, line);
                    try want.append(gpa, '\n');
                }
                if (next == null) break;
            }
            // The language's own page names every word the language defines.
            if (std.mem.eql(u8, entry.name, "msh.md") and std.mem.eql(u8, folder, "docs")) {
                for (builtin_names) |name| {
                    var quoted: [32]u8 = undefined;
                    const q = try std.fmt.bufPrint(&quoted, "`{s}`", .{name});
                    if (std.mem.indexOf(u8, src, q) == null) {
                        wrong += 1;
                        std.debug.print("docs/msh.md does not mention {s}\n", .{q});
                    }
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
    try std.testing.expect(ran > 100);
}

test "a call and a turn give their memory back, and what they answer survives it" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    // An answer made inside a call, of every kind, is the caller's.
    try expectOut(it, "def mk [n] { let a = (range 0 $n | map { $it * 2 }); { n: $n, xs: $a, name: \"item ${n}\", inner: { ok: (ok [$n, \"s${n}\"]) } } }; let r = (mk 3); [(mk 2 | get name), $r.xs, $r.inner.ok]", "item 2\n[0, 2, 4]\nok [3, s3]\n");
    // What was passed in comes back as it was, shared, with new parts beside it.
    try expectOut(it, "def wrap [x] { [$x, (str $x), [$x]] }; let big = [\"a\", \"b\"]; wrap $big | to-data", "[[a, b], \"[a, b]\", [[a, b]]]\n");
    try expectOut(it, "def tab [n] { range 0 $n | map { { id: $it, label: \"row ${it}\" } } }; tab 3 | where id > 0 | get label", "row 1\nrow 2\n");
    // A string built across calls.
    try expectOut(it, "def rep [s, n] { if $n == 0 { \"\" } else { $s + (rep $s ($n - 1)) } }; rep \"ab\" 40 | len", "80\n");
    // Names bound in a loop inside a function outlive the turn that bound them.
    try expectOut(it,
        \\def build [n] {
        \\  let xs = []
        \\  let text = ""
        \\  let rec = { count: 0, last: "" }
        \\  for i in (range 0 $n) {
        \\    let label = "n${i}"
        \\    let xs = $xs + [$label]
        \\    let text = $text + $label
        \\    let rec = { count: $rec.count + 1, last: $label }
        \\    let same = $xs
        \\  }
        \\  { xs: ($xs | len), tail: ($xs | last), text: ($text | len), rec: $rec, same: ($same | first) }
        \\}
        \\build 400 | to-data
    , "{xs: 400, tail: n399, text: 1490, rec: {count: 400, last: n399}, same: n0}\n");
    // Loops inside loops, and a while whose condition makes values.
    try expectOut(it,
        \\def grid [n] {
        \\  let out = []
        \\  let i = 0
        \\  while ($out | len) < $n * $n {
        \\    let row = []
        \\    for j in (range 0 $n) { let row = $row + ["${i}:${j}"] }
        \\    let out = $out + $row
        \\    let i = $i + 1
        \\  }
        \\  $out | join " "
        \\}
        \\grid 3
    , "0:0 0:1 0:2 1:0 1:1 1:2 2:0 2:1 2:2\n");
    // Enough turns that what was replaced is squeezed out, more than once.
    try expectOut(it,
        \\def pile [n] {
        \\  let xs = []
        \\  let keep = "kept before the loop"
        \\  for i in (range 0 $n) {
        \\    let xs = $xs + ["entry number ${i}"]
        \\    let alias = $xs
        \\  }
        \\  [($xs | len), ($xs | first), ($alias | last), $keep]
        \\}
        \\pile 3000 | to-data
    , "[3000, \"entry number 0\", \"entry number 2999\", \"kept before the loop\"]\n");
    try expectOut(it, "range 0 3000 | reduce [] { $acc + [\"v${it}\"] } | last", "v2999\n");
    try expectOut(it, "def sum-strs [n] { range 0 $n | reduce { n: 0, names: [] } { { n: $acc.n + 1, names: $acc.names + [(str $it)] } } }; let r = (sum-strs 2000); [$r.n, ($r.names | last)] | to-data", "[2000, \"1999\"]\n");
    // A function made in a turn and kept is still there after the loop;
    // the ones made and left are gone when their turn ends.
    try expectOut(it,
        \\def makers [n] {
        \\  let fs = []
        \\  for i in (range 0 $n) {
        \\    let k = $i * 10
        \\    let fs = $fs + [(fn [x] { $x + $k })]
        \\    let unused = ([1, 2] | map { $it + $k })
        \\  }
        \\  $fs
        \\}
        \\makers 5 | map { $it 1 } | to-data
    , "[1, 11, 21, 31, 41]\n");
    try expectOut(it, "def last-fn [n] { let f = fn { 0 }; for i in (range 0 $n) { let f = fn { $i } }; $f }; let g = (last-fn 50); g", "49\n");
    // An error raised deep inside carries its words out through every
    // call and turn it leaves, and so does the err a `?` returns.
    try expectRuntime(it, "def deep [n] { if $n == 0 { for x in [1] { fails } } else { deep ($n - 1) } }; deep 20", "fails: as asked");
    try expectOut(it, "def bad [n] { err { code: $n, why: \"no ${n}\" } }; def mid [n] { let v = (bad $n)?; $v }; def top [n] { for i in [1] { let x = (mid $n)? }; 1 }; match (top 7) { err $e => $e.why; ok $v => \"fine\" }", "no 7\n");
    try expectOut(it, "def boom [n] { let label = \"it ${n}\"; [1] | map { $label + 1 } }; match (try { boom 3 }) { err $e => $e; ok _ => \"no\" }", "cannot add a string and a int\n");
    // At the top level a name bound each turn is boxed each turn, and
    // the old box goes with the turn.
    try expectOut(it, "let xs = []; for i in (range 0 300) { let xs = $xs + [\"t${i}\"] }; [($xs | len), ($xs | last)] | to-data", "[300, t299]\n");
    try expectOut(it, "let n = 0; let seen = \"\"; while $n < 50 { let seen = $seen + (str $n); let n = $n + 1 }; $seen | len", "90\n");
    // Rows tested by `where` with a calculation in the test.
    try expectOut(it, "def names [] { ls | where ($it.name | len) > 6 | get name }; names", "big.bin\n");
    // A module read inside a function.
    try expectOut(it, "def via [] { let m = (use lib/math.msh); [($m.double 4), ($m.fact 5)] }; via | to-data", "[8, 120]\n");
    // Match bindings inside a loop.
    try expectOut(it, "def firsts [rows] { let out = []; for r in $rows { match $r { 2 => { }; $x => { let out = $out + [\"<${x}>\"] } } }; $out }; firsts [1, 2, 3] | join \"\"", "<1><3>\n");
}

test "a loop that runs long costs what it holds, not what it has done" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    it.limits.loop_turns = null;
    // Half a million turns making strings, lists and functions, at the
    // top level and in a function: the line's memory stays small.
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "let n = 0; let s = \"\"; while $n < 200000 { let s = \"turn ${n}\"; let xs = ([$n, $n] | map { $it + 1 }); let n = $n + 1 }; $s", "turn 199999\n");
    try std.testing.expect(t.arena_state.queryCapacity() < 256 << 10);
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "def spin [n] { let i = 0; let s = \"\"; let xs = []; while $i < $n { let s = \"turn ${i}\"; let xs = ([$i, $i] | map { $it + 1 }); let i = $i + 1 }; [$s, $xs] }; spin 200000 | to-data", "[\"turn 199999\", [200000, 200000]]\n");
    try std.testing.expect(t.arena_state.queryCapacity() < 512 << 10);
    // A function called for each of many items, making lists as it goes.
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "def work [n] { range 0 20 | map { \"x${it}\" } | filter { ($it | len) > 2 } | len }; range 0 2000 | map { work $it } | reduce 0 { $acc + $it }", "20000\n");
    try std.testing.expect(t.arena_state.queryCapacity() < 1 << 20);
    // Handles opened and left in a loop are closed turn by turn.
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "def serve [n] { for i in (range 0 $n) { let c = (open-sock $i); let d = $c }; 0 }; serve 100", "0\n");
    try std.testing.expectEqual(@as(usize, 100), t.host.dropped);
    t.host.dropped = 0;
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "for i in (range 0 100) { open-sock $i }", "");
    try std.testing.expectEqual(@as(usize, 100), t.host.dropped);
    // An answer big enough to change hands whole, not copied, is still
    // looked into: the strings it points at come out with it, and the
    // functions and handles it holds are held.
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "def rows [n] { range 0 $n | map { { id: $it, name: \"name ${it}\", add: (fn [x] { $x + $it }), tags: [\"t${it}\"] } } }; def twice [n] { rows $n }; let r = (twice 600); let last = ($r | last); [($r | len), $last.name, ($last.add 1), $last.tags]", "600\nname 599\n600\n[t599]\n");
    t.host.dropped = 0;
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "def socks [n] { range 0 $n | map { open-sock $it } }; def held [n] { let s = (socks $n); for i in [1, 2] { let again = $s }; $s }; let s = (held 400); $s | len", "400\n");
    try std.testing.expectEqual(@as(usize, 0), t.host.dropped);
    try expectOut(it, "let s = 0", "");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 400), t.host.dropped);
    // An answer can point into the block that made it: at a string
    // written in the block's body, at what the block captured. The
    // block goes when the call that wrote it ends, and those parts
    // are copied out of it first.
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "def leaf [t] { [1, 2] | map { { kind: \"page\", id: $t.id, tags: $t.tags, n: $it } } }; def tree [t] { let kids = (leaf $t); for i in [1, 2] { let again = ([$i] | map { { kind: \"row\", of: $kids } }) }; { kids: $kids, again: $again } }; let v = (tree { id: \"t1\", tags: [\"a\", \"b\"] }); [($v.kids | get kind), ($v.kids | get id), ($v.kids | last).tags, ($v.again | first).kind, (($v.again | first).of | first).id]", "[page, page]\n[t1, t1]\n[a, b]\nrow\nt1\n");
    // A host that calls a function for each request it serves.
    _ = t.arena_state.reset(.free_all);
    try expectOut(it,
        \\let pages = [{ path: "/", file: "index.html" }, { path: "/about.html", file: "about.html" }]
        \\def page [req] {
        \\  match $req.path {
        \\    "/big" => { status: 200, body: { file: "index.html", repeat: 8192 } }
        \\    _ => (match ($pages | find (fn [p] { $p.path == $req.path })) {
        \\        nothing => { status: 404, body: "no such page" }
        \\        $hit => { status: 200, body: { file: $hit.file } }
        \\      })
        \\  }
        \\}
        \\[(call-with $page { path: "/about.html" } 50), (call-with $page { path: "/none" } 50)]
    , "status  body\n------  ------------------\n200     {file: about.html}\n404     no such page\n");
    // Deep recursion gives each level's memory back on the way out.
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "def fib [n] { if $n < 2 { $n } else { (fib ($n - 1)) + (fib ($n - 2)) } }; fib 18", "2584\n");
    try std.testing.expect(t.arena_state.queryCapacity() < 1 << 20);
}

test "a pipeline is pulled from its end: only what is asked for is made" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    it.limits.loop_turns = null;
    // A range without end, and the verbs over it, make what is taken.
    try expectOut(it, "range 0 | map { $it * 2 } | first 3", "0\n2\n4\n");
    try expectOut(it, "range 0 | filter { $it % 7 == 3 } | first", "3\n");
    try expectOut(it, "range 10 | take-while { $it < 13 }", "10\n11\n12\n");
    try expectOut(it, "range 0 | skip-while { $it < 4 } | first 2", "4\n5\n");
    try expectOut(it, "[(range 0 | any { $it > 5 }), (range 0 | find { $it * $it > 50 }), (range 0 4 | all { $it < 4 })]", "true\n8\ntrue\n");
    // To a program it is a list like any other.
    try expectOut(it, "[(type (range 0 3)), ((range 0 3) == [0, 1, 2]), (range 0 3 | len), ((range 0 3 | map { $it + 1 }) + [9])]", "list\ntrue\n3\n[1, 2, 3, 9]\n");
    try expectOut(it, "let xs = (range 0 3 | map { $it + 1 }); [(type $xs), $xs.1, ($xs | last)]", "list\n2\n3\n");
    try expectOut(it, "range 0 5 | map { { n: $it, sq: $it * $it } } | where sq > 3 | get n", "2\n3\n4\n");
    try expectOut(it, "range 0 4 | map { str $it } | join \"-\"", "0-1-2-3\n");
    // What a function does to each item is done when the item is asked
    // for: two here, where there are ten to map.
    try expectOut(it, "range 0 10 | map { open-sock $it } | first 2 | len", "2\n");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 2), t.host.dropped);
    // `eager` has all of it done, and passes it on.
    t.host.dropped = 0;
    try expectOut(it, "range 0 10 | map { open-sock $it } | eager | first 2 | len", "2\n");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 10), t.host.dropped);
    // A statement in the middle of a function, or the body of a loop,
    // is there for what it does: its list is made though nobody reads it.
    t.host.dropped = 0;
    try expectOut(it, "def side [] { range 0 4 | map { open-sock $it }; for i in [1, 2] { range 0 3 | map { open-sock $it } }; 1 }; side", "1\n");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 10), t.host.dropped);
    // `each` is for what the function does: all of them, and no answer.
    t.host.dropped = 0;
    try expectOut(it, "range 0 7 | each { open-sock $it }", "");
    try std.testing.expectEqual(@as(usize, 7), t.host.dropped); // each as its item is done with
    try expectOut(it, "type ([1, 2] | each { $it })", "nothing\n");
    // A name holds a list that has been made: its work was done once.
    t.host.dropped = 0;
    try expectOut(it, "let socks = (range 0 3 | map { open-sock $it }); [($socks | len), ($socks | len)]", "3\n3\n");
    try expectOut(it, "let socks = 0", "");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 3), t.host.dropped);
    // A function whose last statement is a pipeline hands it on as it is.
    try expectOut(it, "def evens [] { range 0 | filter { $it % 2 == 0 } }; def doubled [] { $in | map { $it * 2 } }; evens | doubled | first 3", "0\n4\n8\n");
    // `for` asks for an item a turn.
    try expectOut(it, "let s = 0; for i in (range 0 | take-while { $it < 5 }) { let s = $s + $i }; [$s, $i]", "10\n4\n");
    try expectOut(it, "def total [n] { let s = 0; let seen = \"\"; for x in (range 0 | map { \"v${it}\" } | first $n) { let s = $s + ($x | len); let seen = $x }; [$s, $seen] }; total 12", "26\nv11\n");
    // An error in a step is an error where the list is made.
    try expectRuntime(it, "[1, 2] | map { $it + \"a\" }", "cannot add a int and a string");
    try expectOut(it, "match (try { [1, 2] | map { $it + \"a\" } }) { err $e => \"caught\"; ok _ => \"no\" }", "caught\n");
    // A list asked for whole has the host's bound.
    it.limits.list_items = 1000;
    try expectRuntime(it, "range 0", "a list of more than 1000 items was asked for whole (this host's limit; `limits` shows and changes it)");
    it.limits.list_items = 1_000_000;
}

test "a source of any size is walked in the memory one item takes" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    it.limits.loop_turns = null;
    // 300,000 lines made, measured, filtered and counted: far more
    // text than the bound below, none of it held.
    const lines = "range 0 300000 | map { \"line number ${it} of a long file\" }";
    const cases = [_][2][]const u8{
        .{ lines ++ " | filter { ($it | len) > 30 } | len", "299000\n" },
        .{ lines ++ " | reduce 0 { $acc + ($it | len) }", "9788890\n" },
        .{ "let n = 0; " ++ lines ++ " | each { $it | len }; $n", "0\n" },
        .{ "let n = 0; for l in (" ++ lines ++ ") { let n = $n + ($l | len) }; $n", "9788890\n" },
        .{ "def count [] { let n = 0; for l in $in { let n = $n + 1 }; $n }; " ++ lines ++ " | count", "300000\n" },
        .{ "def long [] { $in | filter { ($it | len) > 31 } }; " ++ lines ++ " | long | where ($it | len) > 31 | first 2 | join \"; \"", "line number 10000 of a long file; line number 10001 of a long file\n" },
    };
    for (cases) |c| {
        _ = t.arena_state.reset(.free_all);
        try expectOut(it, c[0], c[1]);
        if (t.arena_state.queryCapacity() >= 256 << 10) std.debug.print("{d} KB for: {s}\n", .{ t.arena_state.queryCapacity() >> 10, c[0] });
        try std.testing.expect(t.arena_state.queryCapacity() < 256 << 10);
    }
}

test "the lines of a text the host reads a piece at a time" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    it.limits.loop_turns = null;
    // Lines come out whole though they lie across the pieces read, the
    // last one too, which has no end.
    try expectOut(it, "(text-lines 3)?", "row 00000000\nrow 00000001\nrow 00000002\n");
    try expectOut(it, "(text-lines 5000)? | len", "5000\n");
    try expectOut(it, "(text-lines 5000)? | last", "row 00004999\n");
    try expectOut(it, "(text-lines 0)? | len", "0\n");
    // Only as much is read as is asked for: one piece here, of a text
    // that would be a hundred megabytes.
    t.host.reads = 0;
    try expectOut(it, "(text-lines 8000000)? | filter { $it != \"row 00000000\" } | first 2", "row 00000001\nrow 00000002\n");
    try std.testing.expectEqual(@as(usize, 1), t.host.reads);
    // Kept in a name, it is the list; in a result it is the list too.
    try expectOut(it, "let ls = (text-lines 3)?; [(type $ls), ($ls | len), $ls.1]", "list\n3\nrow 00000001\n");
    try expectOut(it, "match (text-lines 2) { ok $ls => ($ls | len); err $e => $e }", "2\n");
    // Four megabytes of text, read, filtered and counted, in half of
    // one (memory is taken from the line 64 KB at a time): it is never
    // there whole.
    const cases = [_][2][]const u8{
        .{ "(text-lines 320000)? | len", "320000\n" },
        .{ "(text-lines 320000)? | filter { $it > \"row 00319997\" } | join \" \"", "row 00319998 row 00319999\n" },
        .{ "(text-lines 320000)? | where ($it | len) == 12 | reduce 0 { $acc + 1 }", "320000\n" },
        .{ "let n = 0; for l in (text-lines 320000)? { let n = $n + ($l | len) }; $n", "3840000\n" },
        .{ "def tally [] { let n = 0; for l in $in { let n = $n + 1 }; $n }; (text-lines 320000)? | tally", "320000\n" },
    };
    for (cases) |c| {
        _ = t.arena_state.reset(.free_all);
        try expectOut(it, c[0], c[1]);
        if (t.arena_state.queryCapacity() >= 512 << 10) std.debug.print("{d} KB for: {s}\n", .{ t.arena_state.queryCapacity() >> 10, c[0] });
        try std.testing.expect(t.arena_state.queryCapacity() < 512 << 10);
    }
}

test "what a host hands over an item at a time: a connection's lines" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    // Taken as they are asked for, and what was not asked for is still
    // to come: the next walk goes on where the last one stopped.
    try expectOut(it, "let s = (open-sock 1); [(stream-lines $s | first 2), (stream-lines $s | first), (stream-lines $s | map { $it | len } | reduce 0 { $acc + $it })]", "[sent 1, sent 2]\nsent 3\n18\n");
    try expectOut(it, "stream-lines $s | len", "0\n");
    // The recipe holds the connection: it is not closed under it.
    t.host.streamed = 0;
    t.host.dropped = 0;
    try expectOut(it, "def from-new [] { stream-lines (open-sock 2) | filter { $it != \"sent 1\" } }; from-new | first", "sent 2\n");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 1), t.host.dropped);
    // A failure while it is walked ends the line, and `try` has it.
    try expectOut(it, "close-sock $s; match (try { stream-lines $s | first }) { err $e => $e; ok _ => \"no\" }", "stream-lines: the socket is closed\n");
}

test "bytes as numbers: hex, frames, and matching on them" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    it.limits.loop_turns = null;
    try expectOut(it, "[0x7e, 0xFF, 0x0, (0x10 + 1), (type 0x7e)]", "126\n255\n0\n17\nint\n");
    try expectOut(it, "[(type 0x), (type 0xzz), (type 7e)]", "string\nstring\nstring\n");
    // Bytes to ints and back.
    try expectOut(it, "\"az\" | to-bytes | to-ints", "97\n122\n");
    try expectOut(it, "[0x68, 0x69] | to-bytes | from-bytes", "hi\n");
    try expectOut(it, "range 97 100 | to-bytes | from-bytes", "abc\n");
    try expectRuntime(it, "[1, 256] | to-bytes", "to-bytes: item 1 is 256; a byte is 0 to 255");
    try expectRuntime(it, "[1, \"a\"] | to-bytes", "to-bytes: input is a list, not string | bytes | [int]");
    // `chunk` cuts a list into lots, as it is asked for.
    try expectOut(it, "range 0 7 | chunk 3 | map { $it | len }", "3\n3\n1\n");
    try expectOut(it, "range 0 | chunk 4 | first 2", "[0, 1, 2, 3]\n[4, 5, 6, 7]\n");
    try expectOut(it, "[] | chunk 2 | len", "0\n");
    try expectRuntime(it, "[1] | chunk 0", "chunk: size is 0; it is how many items go in each, 1 or more");
    // A frame is a list, and `match` takes it apart.
    try expectOut(it,
        \\def read-frame [f] {
        \\  match $f {
        \\    [0x7e, 0x01, $hi, $lo] => { kind: "reading", value: $hi * 256 + $lo }
        \\    [0x7e, 0x02, ..$rest] => { kind: "status", value: ($rest | len) }
        \\    [0x7e, ..$rest] => { kind: "unknown", value: 0 }
        \\    _ => { kind: "noise", value: 0 }
        \\  }
        \\}
        \\[0x7e, 0x01, 0x01, 0x2c, 0x7e, 0x02, 0, 0, 0x10, 0x01, 0, 0, 0x7e, 0x09, 1, 1] | chunk 4 | map { read-frame $it } | get kind
    , "reading\nstatus\nnoise\nunknown\n");
    try expectOut(it, "[0x7e, 0x01, 0x01, 0x2c] | chunk 4 | map { match $it { [0x7e, 0x01, $hi, $lo] => ($hi * 256 + $lo); _ => 0 } }", "300\n");
}

test "the bits of an int: operators that are words, and fields by width" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "[(0xA5 bit-and 0x0f), (0xA0 bit-or 0x05), (0xff bit-xor 0x0f), (1 shift-left 4), (0xA5 shift-right 4), (bit-not 0), ((bit-not 0x0f) bit-and 0xff)]", "5\n165\n240\n16\n10\n-1\n240\n");
    // They bind as + and * do, and tighter than a comparison.
    try expectOut(it, "[(1 bit-or 2 bit-and 3), (1 + 2 shift-left 4), (0x80 bit-and 0xf0 == 0x80), (2 * 3 bit-or 1)]", "3\n33\ntrue\n7\n");
    try expectOut(it, "let hi = 0x12; let lo = 0x34; ($hi shift-left 8) bit-or $lo", "4660\n");
    try expectOut(it, "def is-set [flags, bit] { ($flags shift-right $bit) bit-and 1 == 1 }; [(is-set 0x05 0), (is-set 0x05 1), (is-set 0x05 2)]", "true\nfalse\ntrue\n");
    try expectOut(it, "-8 shift-right 1", "-4\n");
    try expectRuntime(it, "1 bit-and \"a\"", "bit-and needs two ints, got a int and a string");
    try expectRuntime(it, "1.5 shift-left 1", "shift-left needs two ints, got a float and a int");
    try expectRuntime(it, "1 shift-left 64", "shift-left: 64 places; an int has 64 bits, so 0 to 63");
    try expectRuntime(it, "0x4000000000000000 shift-left 1", "the answer does not fit in an int");
    try expectRuntime(it, "bit-not true", "bit-not needs an int, got a bool");
    // As a word where a value goes, one of them is itself, quoted.
    try expectOut(it, "\"bit-and\" | len", "7\n");
    // Fields by width, the first from the top bit.
    try expectOut(it, "0xA5 | bits [4, 4]", "10\n5\n");
    try expectOut(it, "0xA5 | bits [1, 1, 2, 4]", "1\n0\n2\n5\n");
    try expectOut(it, "[0x7e, 0x1a, 0x01, 0x2c] | bits [8, 4, 4, 16]", "126\n1\n10\n300\n");
    try expectOut(it, "\"AB\" | to-bytes | bits [4, 12]", "4\n322\n");
    try expectOut(it, "0x1234 | bits [4, 12]", "1\n564\n");
    try expectOut(it, "[0xff, 0x00, 0xff] | bits [3, 13, 8]", "7\n7936\n255\n");
    // And back.
    try expectOut(it, "[10, 5] | from-bits [4, 4]", "165\n");
    try expectOut(it, "[0x7e, 1, 10, 300] | from-bits [8, 4, 4, 16]", "126\n26\n1\n44\n");
    try expectOut(it, "([0x7e, 0x1a, 0x01, 0x2c] | bits [8, 4, 4, 16] | from-bits [8, 4, 4, 16]) == [0x7e, 0x1a, 0x01, 0x2c]", "true\n");
    // A frame with fields narrower than a byte, matched.
    try expectOut(it,
        \\def decode [frame] {
        \\  match ($frame | bits [8, 4, 4, 16]) {
        \\    [0x7e, 1, $chan, $value] => { chan: $chan, value: $value }
        \\    [0x7e, $kind, $chan, _] => { chan: $chan, value: 0 - $kind }
        \\    _ => { chan: -1, value: 0 }
        \\  }
        \\}
        \\[0x7e, 0x1a, 0x01, 0x2c, 0x7e, 0x23, 0, 0, 0, 0, 0, 0] | chunk 4 | map { decode $it } | get value
    , "300\n-2\n0\n");
    try expectRuntime(it, "0xA5 | bits [4, 3]", "bits: 165 does not fit in the 7 bits the widths come to");
    try expectRuntime(it, "[1, 2] | bits [8, 4]", "bits: the widths come to 12 bits and there are 16 (2 bytes)");
    try expectRuntime(it, "[1, 300] | bits [8, 8]", "bits: item 1 is 300; a byte is 0 to 255");
    try expectRuntime(it, "5 | bits [0]", "bits: width 0 is 0; a field is 1 to 63 bits");
    try expectRuntime(it, "[16, 0] | from-bits [4, 4]", "from-bits: value 0 is 16, which does not fit in 4 bits");
    try expectRuntime(it, "[1] | from-bits [4]", "from-bits: the widths come to 4 bits, which is not a whole number of bytes");
    try expectRuntime(it, "[1, 2] | from-bits [8]", "from-bits: 2 values for 1 widths");
}

test "sort, uniq and last over a list still to be made" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    it.limits.loop_turns = null;
    // `uniq` gives each new item as it is met, so it can be stopped.
    try expectOut(it, "range 0 | map { $it % 5 } | uniq | first 3", "0\n1\n2\n");
    try expectOut(it, "range 0 20 | map { $it % 4 } | uniq", "0\n1\n2\n3\n");
    try expectOut(it, "range 0 6 | map { { k: $it % 2, tag: \"t\" } } | uniq | get k", "0\n1\n");
    try expectOut(it, "range 0 5 | map { 1.0 * ($it % 2) } | uniq | len", "2\n");
    // What is the same: a number of the same worth, in an item and in
    // a row's fields; a record whatever order its fields are in; a
    // list item for item. And a list, a table and a list still to be
    // made agree.
    try expectOut(it, "[1, 1.0, 2, \"1\", 2.0, 1] | uniq", "1\n2\n1\n");
    try expectOut(it, "[{ a: 1, b: x }, { b: x, a: 1.0 }, { a: 2, b: x }] | uniq | get a", "1\n2\n");
    try expectOut(it, "[[1, 2], [1, 2], [2, 1], [], []] | uniq | len", "3\n");
    try expectOut(it, "[(ok 1), (ok 1), (err 1), null, null, true] | uniq | len", "4\n");
    try expectOut(it, "ls | select type | uniq | len", "2\n");
    // Very many different items: each is found by what it holds.
    try expectOut(it, "range 0 60000 | uniq | len", "60000\n");
    try expectOut(it, "range 0 60000 | map { \"k${it}\" } | uniq | len", "60000\n");
    try expectOut(it, "range 0 200000 | map { $it % 1000 } | uniq | len", "1000\n");
    // `last` goes to the end and keeps only what it will answer.
    try expectOut(it, "[(range 0 1000 | map { \"n${it}\" } | last), (range 0 0 | last), (range 0 3 | last 0 | len)]", "n999\n\n0\n");
    try expectOut(it, "range 0 1000 | map { \"n${it}\" } | last 3", "n997\nn998\nn999\n");
    try expectOut(it, "range 0 2 | last 5", "0\n1\n");
    // `sort` needs every item; `sort | first N` keeps the best N.
    try expectOut(it, "range 0 50 | map { ($it * 37) % 50 } | sort | first 4", "0\n1\n2\n3\n");
    try expectOut(it, "range 0 50 | map { ($it * 37) % 50 } | sort --desc | first 3", "49\n48\n47\n");
    try expectOut(it, "range 0 50 | map { ($it * 37) % 50 } | sort | first", "0\n");
    try expectOut(it, "range 0 7 | map { ($it * 3) % 7 } | sort", "0\n1\n2\n3\n4\n5\n6\n");
    try expectOut(it, "range 0 7 | map { ($it * 3) % 7 } | sort | last 2", "5\n6\n");
    // By a column, and items that compare the same stay as they came.
    try expectOut(it, "range 0 40 | map { { n: $it, k: $it % 3 } } | sort-by k | first 3 | get n", "0\n3\n6\n");
    try expectOut(it, "range 0 40 | map { { n: $it, k: $it % 3 } } | sort-by k --desc | first 2 | get n", "2\n5\n");
    try expectOut(it, "range 0 6 | map { { n: $it, k: $it % 3 } } | sort-by k | get n", "0\n3\n1\n4\n2\n5\n");
    try expectRuntime(it, "range 0 3 | map { if $it == 2 { \"a\" } else { $it } } | sort | first 2", "sort: the list holds a int and a string, which have no order");
    try expectRuntime(it, "range 0 3 | map { { n: $it } } | sort | first 1", "sort: records have no order of their own; sort-by COLUMN sorts them by a field");
    try expectRuntime(it, "range 0 3 | map { { n: $it } } | sort-by m | first 1", "sort-by: no column 'm'");
    // 300,000 lines: the ten that sort first, the last five, and the
    // distinct ones, none of it needing the lines held.
    const lines = "range 0 300000 | map { \"line ${it} of many\" }";
    const cases = [_][2][]const u8{
        .{ lines ++ " | sort | first 3 | join \"; \"", "line 0 of many; line 1 of many; line 10 of many\n" },
        .{ lines ++ " | sort --desc | first", "line 99999 of many\n" },
        .{ lines ++ " | last 2 | join \"; \"", "line 299998 of many; line 299999 of many\n" },
        .{ lines ++ " | map { $it | len } | uniq | map { str $it } | join \",\"", "14,15,16,17,18,19\n" },
        .{ "range 0 300000 | map { { n: $it, k: ($it * 7919) % 300007 } } | sort-by k | first 2 | get k", "0\n1\n" },
    };
    for (cases) |c| {
        _ = t.arena_state.reset(.free_all);
        try expectOut(it, c[0], c[1]);
        if (t.arena_state.queryCapacity() >= 256 << 10) std.debug.print("{d} KB for: {s}\n", .{ t.arena_state.queryCapacity() >> 10, c[0] });
        try std.testing.expect(t.arena_state.queryCapacity() < 256 << 10);
    }
}

test "what uniq has met is in the line's memory, and is given back" {
    // A heap too small for what is met: the pool on moss is a megabyte,
    // and a set of different items may be as large as a line may be.
    const Pool = @import("pool.zig").Pool(256, 192); // 48 KB, freed and used again as the hosts' is
    const heap = try std.testing.allocator.create(Pool);
    defer std.testing.allocator.destroy(heap);
    heap.* = .{};
    var line = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer line.deinit();
    var host = TestHost{};
    var it = Interp.init(line.allocator(), heap.allocator(), .{ .ctx = &host, .call = TestHost.call, .signature = TestHost.signature });
    it.limits.loop_turns = null;
    _ = try it.run("range 0 30000 | map { \"a different item, number ${it}\" } | uniq | len");
    try std.testing.expectEqualStrings("30000\n", it.out.items);
    // Asked for again and again, in a loop in a function and at the
    // top: the blocks one walk gives back are the next one's.
    _ = line.reset(.free_all);
    _ = try it.run("def distinct [n] { range 0 $n | map { $it % 500 } | uniq | len }; let total = 0; for i in (range 0 300) { let total = $total + (distinct 2000) }; $total");
    try std.testing.expectEqualStrings("150000\n", it.out.items);
    try std.testing.expect(line.queryCapacity() < 512 << 10);
    _ = line.reset(.free_all);
    _ = try it.run("def many [] { let n = 0; for i in (range 0 300) { let n = $n + (range 0 2000 | map { $it % 500 } | uniq | len) }; $n }; many");
    try std.testing.expectEqualStrings("150000\n", it.out.items);
    try std.testing.expect(line.queryCapacity() < 512 << 10);
    // The line's memory reset with a walk's box not yet freed (the
    // statement that made it was the line's last): nothing is touched.
    _ = line.reset(.free_all);
    _ = try it.run("range 0 100 | uniq | len");
    _ = line.reset(.free_all);
    _ = try it.run("range 0 100 | uniq | len");
    try std.testing.expectEqualStrings("100\n", it.out.items);
    _ = line.reset(.free_all);
    it.lineReset();
    it.deinit();
    for (heap.used) |u| try std.testing.expect(!u);
}

test "adding to a list or a string costs what is added, and changes nothing else" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    it.limits.loop_turns = null;
    // Two lists made from one: each has its own end, and the one they
    // were made from is as it was. At the top level and in a function.
    try expectOut(it, "let a = [1, 2]; let b = $a + [3]; let c = $a + [4]; [$a, $b, $c]", "[1, 2]\n[1, 2, 3]\n[1, 2, 4]\n");
    try expectOut(it, "def two [] { let a = [1] + [2]; let b = $a + [3]; let c = $a + [4]; let d = $b + [5]; let e = $b + [6]; [$a, $b, $c, $d, $e] }; two", "[1, 2]\n[1, 2, 3]\n[1, 2, 4]\n[1, 2, 3, 5]\n[1, 2, 3, 6]\n");
    try expectOut(it, "def words [] { let a = \"ab\" + \"cd\"; let b = $a + \"X\"; let c = $a + \"Y\"; [$a, $b, $c] }; words", "abcd\nabcdX\nabcdY\n");
    // A name that shares its value with another grows on its own.
    try expectOut(it, "let a = [1]; let a = $a + [2]; let b = $a; let a = $a + [3]; let b = $b + [9]; let a = $a + [4]; [$a, $b]", "[1, 2, 3, 4]\n[1, 2, 9]\n");
    try expectOut(it, "let s = \"a\"; let s = $s + \"b\"; let u = $s; let s = $s + \"c\"; let u = $u + \"Z\"; [$s, $u]", "abc\nabZ\n");
    // In a loop in a function: the name grows, a second name that was
    // the same list does not, and what was passed in is untouched.
    try expectOut(it,
        \\def grow [start, n] {
        \\  let xs = $start
        \\  let seen = []
        \\  let text = ""
        \\  for i in (range 0 $n) {
        \\    if $i == 2 { let seen = $xs }
        \\    let xs = $xs + ["n${i}"]
        \\    let text = $text + "${i},"
        \\  }
        \\  [$xs, $seen, $text]
        \\}
        \\let orig = [zero]; [(grow $orig 5), $orig]
    , "[[zero, n0, n1, n2, n3, n4], [zero, n0, n1], 0,1,2,3,4,]\n[zero]\n");
    // More lists growing at once than are remembered: slower, and right.
    try expectOut(it,
        \\def many [n] {
        \\  let a = []; let b = []; let c = []; let d = []; let e = []; let f = []; let g = []; let h = []; let i = []; let j = []
        \\  for k in (range 0 $n) {
        \\    let a = $a + [$k]; let b = $b + [$k]; let c = $c + [$k]; let d = $d + [$k]; let e = $e + [$k]
        \\    let f = $f + [$k]; let g = $g + [$k]; let h = $h + [$k]; let i = $i + [$k]; let j = $j + [$k]
        \\  }
        \\  [$a, $e, $j] | map { ($it | len) * 1000 + ($it | last) }
        \\}
        \\many 40
    , "40039\n40039\n40039\n");
    // What a function hands to its last call, and what `reduce`
    // carries, grow the same way.
    try expectOut(it, "def gather [n, acc] { if $n == 0 { $acc } else { gather ($n - 1) ($acc + [\"i${n}\"]) } }; let g = (gather 300 [start]); [($g | len), ($g | first), $g.1, ($g | last)]", "301\nstart\ni300\ni1\n");
    try expectOut(it, "let r = (range 0 300 | reduce [] { $acc + [\"v${it}\"] }); [($r | len), ($r | first), ($r | last)]", "300\nv0\nv299\n");
    try expectOut(it, "[a, b, c] | reduce \"\" { $acc + $it + \"-\" }", "a-b-c-\n");
    try expectOut(it, "let r = ([1, 2, 3] | reduce [[]] { $acc + [($acc | last) + [$it]] }); $r", "[]\n[1]\n[1, 2]\n[1, 2, 3]\n");
    // Functions and handles added are held: at the top, and in a loop.
    t.host.dropped = 0;
    try expectOut(it, "let socks = []; for i in (range 0 6) { let socks = $socks + [(open-sock $i)] }; $socks | len", "6\n");
    try std.testing.expectEqual(@as(usize, 0), t.host.dropped);
    try expectOut(it, "def held [n] { let hs = []; let fs = []; for i in (range 0 $n) { let hs = $hs + [(open-sock $i)]; let k = $i; let fs = $fs + [(fn [x] { $x + $k })] }; [($hs | len), ($fs | map { $it 100 })] }; held 4", "4\n[100, 101, 102, 103]\n");
    try std.testing.expectEqual(@as(usize, 4), t.host.dropped);
    try expectOut(it, "let socks = 0", "");
    it.reclaim();
    try std.testing.expectEqual(@as(usize, 10), t.host.dropped);
    // Many items: by the item, not by the list. Each of these was a
    // copy of the whole list a turn, and would not finish here.
    _ = t.arena_state.reset(.free_all);
    try expectOut(it, "def build [n] { let xs = []; for i in (range 0 $n) { let xs = $xs + [\"item ${i}\"] }; [($xs | len), ($xs | last)] }; build 60000", "60000\nitem 59999\n");
    try expectOut(it, "def text [n] { let s = \"\"; let i = 0; while $i < $n { let s = $s + \"ab\"; let i = $i + 1 }; $s | len }; text 120000", "240000\n");
    try expectOut(it, "let xs = []; for i in (range 0 60000) { let xs = $xs + [$i] }; [($xs | len), ($xs | last)]", "60000\n59999\n");
    try expectOut(it, "let s = \"\"; for i in (range 0 120000) { let s = $s + \"x\" }; $s | len", "120000\n");
    try expectOut(it, "range 0 60000 | reduce [] { $acc + [$it] } | len", "60000\n");
    try expectOut(it, "def gather [n, acc] { if $n == 0 { $acc } else { gather ($n - 1) ($acc + [$n]) } }; gather 60000 [] | len", "60000\n");
    try expectOut(it, "let xs = 0; let s = 0", "");
}

test "a list built in a function costs a few times what it holds, not ten" {
    // The line as moss gives it: a fixed buffer, which hands nothing
    // back, so what the interpreter does not use again is gone.
    const storage = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(storage);
    var line = std.heap.FixedBufferAllocator.init(storage);
    var host = TestHost{};
    var it = Interp.init(line.allocator(), std.testing.allocator, .{ .ctx = &host, .call = TestHost.call, .signature = TestHost.signature });
    defer it.deinit();
    it.limits.loop_turns = null;
    _ = try it.run("def build [n] { let xs = []; for i in (range 0 $n) { let xs = $xs + [\"item ${i}\"] }; $xs | len }");
    // 4,000 items of some 50 bytes each, in a megabyte: it took 1.5.
    const cases = [_][2][]const u8{
        .{ "build 4000", "4000\n" },
        .{ "def gather [n, acc] { if $n == 0 { $acc } else { gather ($n - 1) ($acc + [\"item ${n}\"]) } }; gather 4000 [] | len", "4000\n" },
        .{ "range 0 4000 | reduce [] { $acc + [\"v${it}\"] } | len", "4000\n" },
        .{ "let xs = (range 0 5000 | map { \"item ${it}\" }); $xs | len", "5000\n" },
        .{ "def rows [n] { range 0 $n | map { { id: $it, name: \"row ${it}\" } } }; rows 2500 | where id > 5 | len", "2494\n" },
    };
    for (cases) |c| {
        line.reset();
        _ = it.run(c[0]) catch |e| {
            std.debug.print("{t}: {s}\n  in: {s}\n", .{ e, it.err_msg, c[0] });
            return e;
        };
        try std.testing.expectEqualStrings(c[1], it.out.items);
    }
    // Pieces given back are joined: after all that, what is free is a
    // few large pieces, not one for every size a list has been.
    try std.testing.expect(it.lumps.free.items.len <= 6);
    line.reset();
    _ = try it.run("let xs = 0");
}

test "exact numbers: made from text and ints, never from a float" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "0.1 + 0.2 == 0.3", "false\n");
    try expectOut(it, "(exact \"0.1\") + (exact \"0.2\") == (exact \"0.3\")", "true\n");
    try expectOut(it, "exact \"0.1\"", "0.1\n");
    try expectOut(it, "exact 2 | type", "exact\n");
    try expectOut(it, "exact \"1/3\"", "0.(3)\n");
    try expectOut(it, "\"22/7\" | exact", "3.(142857)\n");
    try expectOut(it, "exact (exact \"1/3\")", "0.(3)\n");
    try expectOut(it, "exact \"pi\"", "3.141592653589793238462643383279502884197\u{2026}\n");
    try expectOut(it, "exact 9223372036854775807", "9223372036854775807\n");
    try expectRuntime(it, "exact 0.1", "exact: " ++ Interp.float_not_exact);
    try expectRuntime(it, "exact \"0.1 +\"", "exact: not a number: \"0.1 +\" (it stops making sense at byte 5)");
    try expectRuntime(it, "exact \"1/0\"", "exact: division by zero");
    try expectRuntime(it, "exact [1]", "exact: value is a list, not exact | int | string | float");
}

test "exact numbers: operators, ints promoted, floats refused" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "(exact 1) + 2", "3\n");
    try expectOut(it, "2 - (exact \"1/2\")", "1.5\n");
    try expectOut(it, "(exact 3) * (exact \"1/3\")", "1\n");
    try expectOut(it, "(exact 1) / 3", "0.(3)\n");
    try expectOut(it, "1 / (exact 3) * 3 | type", "exact\n");
    try expectOut(it, "(exact \"7/2\") % 2", "1.5\n");
    try expectOut(it, "(exact \"-7/2\") % 2", "-1.5\n");
    try expectOut(it, "-(exact \"1/3\")", "-0.(3)\n");
    try expectOut(it, "let x = (exact \"1/3\"); -$x", "-0.(3)\n");
    try expectRuntime(it, "(exact 1) / 0", "/: division by zero");
    try expectRuntime(it, "(exact 1) % (exact 0)", "%: division by zero");
    try expectRuntime(it, "1.5 + (exact 1)", "+ of a float and an exact number: " ++ Interp.float_not_exact);
    try expectRuntime(it, "(exact 1) * 0.5", "* of a float and an exact number: " ++ Interp.float_not_exact);
    try expectRuntime(it, "(exact 1) + \"a\"", "cannot add a exact and a string");
    try expectRuntime(it, "(exact 1) - [1]", "arithmetic needs numbers, got a exact and a list");
    try expectRuntime(it, "(exact 1) bit-and 1", "bit-and needs two ints, got a exact and a int");
    // The functions, and powers.
    try expectOut(it, "exact-sqrt 2", "1.414213562373095048801688724209698078569\u{2026}\n");
    try expectOut(it, "(exact-sqrt 2) * (exact-sqrt 8)", "4\n");
    try expectOut(it, "exact-sin (exact \"pi/6\")", "0.5\n");
    try expectOut(it, "exact-ln (exact-exp 5)", "5\n");
    try expectOut(it, "exact-log 1000", "3\n");
    try expectOut(it, "exact-abs -3", "3\n");
    try expectOut(it, "(exact-pow 2 \"1/2\") == (exact-sqrt 2)", "true\n");
    try expectOut(it, "exact-pow (exact \"2/3\") -3", "3.375\n");
    try expectOut(it, "(exact-atan 1) == (exact \"pi\") / 4", "true\n");
    try expectRuntime(it, "exact-sqrt -1", "exact-sqrt: the answer is not a real number");
    try expectRuntime(it, "exact-ln 0", "exact-ln: the answer is not a real number");
    try expectRuntime(it, "exact-sqrt 2.0", "exact-sqrt: " ++ Interp.float_not_exact);
}

test "exact numbers: comparisons are right or refuse" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "(exact \"1/3\") < (exact \"0.34\")", "true\n");
    try expectOut(it, "(exact \"1/3\") >= (exact \"1/3\")", "true\n");
    try expectOut(it, "(exact \"1/3\") != 0", "true\n");
    try expectOut(it, "(exact-sqrt 2) > (exact \"1.41421356237\")", "true\n");
    try expectOut(it, "(exact \"pi\") < (exact \"355/113\")", "true\n");
    try expectOut(it, "(exact \"4/2\") == 2", "true\n");
    try expectOut(it, "3 > (exact \"e\")", "true\n");
    try expectOut(it, "(exact 1) == null", "false\n");
    try expectRuntime(it, "(exact \"sin(1)^2 + cos(1)^2\") == 1", "==: cannot tell these exact numbers apart: they agree to as many digits as this works to (about 1,200) and may be equal");
    try expectRuntime(it, "(exact 1) < 1.5", "< of a float and an exact number: " ++ Interp.float_not_exact);
    try expectRuntime(it, "(exact 1) == \"1\"", "cannot compare a exact with a string");
    try expectOut(it, "match (exact \"4/2\") { 2 => \"two\", _ => \"other\" }", "two\n");
    try expectOut(it, "match (exact \"5/2\") { 2 => \"two\", _ => \"other\" }", "other\n");
    try expectOut(it, "[(exact \"1/2\"), 0, (exact \"1/3\"), -1] | sort", "-1\n0\n0.(3)\n0.5\n");
    try expectOut(it, "[{ n: (exact \"1/2\") }, { n: (exact \"1/3\") }] | sort-by n | get n", "0.(3)\n0.5\n");
    try expectRuntime(it, "[(exact \"1/2\"), 0.5] | sort", "sort: " ++ Interp.float_not_exact);
    try expectOut(it, "[(exact 2), 2, (exact \"4/2\"), 3] | uniq | len", "2\n");
}

test "exact numbers: str, type, int, float, round, shapes, data" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    try expectOut(it, "str ((exact \"1\") / 3)", "0.(3)\n");
    try expectOut(it, "str ((exact \"1\") / 3) | type", "string\n");
    try expectOut(it, "let x = (exact \"1/7\"); \"x is ${x}\"", "x is 0.(142857)\n");
    try expectOut(it, "type (exact 1)", "exact\n");
    try expectOut(it, "exact-write (exact \"1/3\") 10 | to-data", "{text: \"0.(3)\", whole: true, fraction: \"1/3\", approx: false, exact: \"\"}\n");
    try expectOut(it, "exact-sqrt 8 | exact-write 6 | get exact", "2\u{221a}2\n");
    try expectOut(it, "exact-write \"sin(1)^2 + cos(1)^2\" | get text", "\u{2248} 1\n");
    try expectOut(it, "int (exact \"4/2\")", "2\n");
    try expectOut(it, "int (exact \"5/2\")", "err not a whole number: 2.5\n");
    try expectOut(it, "int (exact \"2^70\")", "err too large for an int: 1180591620717411303424\n");
    try expectOut(it, "float (exact \"1/3\")", "0.3333333333333333\n");
    try expectOut(it, "(float (exact \"1/10\"))? == 0.1", "true\n");
    try expectOut(it, "float (exact \"10^400\")", "err too large for a float\n");
    try expectOut(it, "round (exact \"5/2\")", "3\n");
    try expectOut(it, "round (exact \"-5/2\")", "-3\n");
    try expectOut(it, "floor (exact \"-5/2\")", "-3\n");
    try expectOut(it, "ceil (exact \"-5/2\")", "-2\n");
    try expectOut(it, "floor (exact-sqrt 2) | type", "exact\n");
    try expectOut(it, "floor ((exact \"pi\") * 1000000)", "3141592\n");
    try expectRuntime(it, "floor (exact \"sin(1)^2 + cos(1)^2\")", "floor: cannot tell: a value could not be told apart from zero, or from the edge it was being taken to, with as many digits as this works to");
    // Shapes.
    try expectOut(it, "def half [x: exact] { $x / 2 }; half (exact 3)", "1.5\n");
    try expectRuntime(it, "half 3", "half: x is 3, not exact");
    try expectOut(it, "exact 1 | check (shape exact) | type", "result\n");
    try expectOut(it, "(signature exact-sqrt).returns", "exact\n");
    // Data: written as the code that makes it, and read back equal.
    try expectOut(it, "exact \"1/3\" | to-data", "(exact \"1/3\")\n");
    try expectOut(it, "[(exact \"-3/4\"), { x: (exact-sqrt 2) }] | to-data", "[(exact \"-3/4\"), {x: (exact \"sqrt(2)\")}]\n");
    try expectOut(it, "let v = (exact \"pi/7 + sqrt(3)\"); ($v | to-data | from-data) == $v", "true\n");
    try expectOut(it, "{ a: (exact \"1/3\") } | to-data | from-data | get a | type", "exact\n");
    try expectRuntime(it, "from-data \"(exact \\\"1/\\\")\"", "data: exact: not a number: \"1/\" (it stops making sense at byte 2)");
    try expectRuntime(it, "from-data \"(other \\\"1\\\")\"", "data: literal expected (no commands, variables, or operators)");
    try expectRuntime(it, "exact 1 | to-json", "to-json: JSON has no exact numbers; write one as text first (str, or exact-write)");
}

test "exact numbers: kept across lines, calls, closures, lists, pipes and loops" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    // Bound at the prompt, used on later lines.
    try expectOut(it, "let third = (exact 1) / 3", "");
    try expectOut(it, "let tenth = (exact \"0.1\")", "");
    try expectOut(it, "$third * 3", "1\n");
    // Returned from a function made inside it, and captured by a closure.
    try expectOut(it, "def frac [n, d] { let q = (exact $n) / $d; $q }; let f = (frac 2 6); $f == $third", "true\n");
    try expectOut(it, "def adder [x] { fn [y] { $x + $y } }; let add-third = (adder $third); $add-third 1", "1.(3)\n");
    try expectOut(it, "$add-third $tenth", "0.4(3)\n");
    // In a list and a record that outlive the line.
    try expectOut(it, "let xs = [$third, (exact-sqrt 2), ((exact 1) / 7)]; let r = { a: ($xs | last), b: [$tenth] }", "");
    try expectOut(it, "$xs | map { str $it } | join \" \"", "0.(3) 1.414213562373095048801688724209698078569\u{2026} 0.(142857)\n");
    try expectOut(it, "$r.a + $r.b.0", "0.2(428571)\n");
    // Through a pipe and a map.
    try expectOut(it, "range 1 4 | map { (exact 1) / $it } | reduce (exact 0) { $acc + $it }", "1.8(3)\n");
    // A loop: ten thousand tenths are a thousand, exactly.
    try expectOut(it, "let s = (exact 0); for i in (range 0 10000) { let s = $s + $tenth }; $s", "1000\n");
    try expectOut(it, "def sum-to [n] { let s = (exact 0); for i in (range 1 ($n + 1)) { let s = $s + (exact 1) / $i }; $s }; sum-to 20 | exact-write | get fraction", "55835135/15519504\n");
    // The names went away with their values: the leak check at stop.
    try expectOut(it, "let third = 0; let xs = 0; let r = 0; let f = 0; let add-third = 0; let s = 0", "");
}

test "exact numbers: a value that grows past the bound is refused, not kept" {
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const it = &t.it;
    // A fraction squared: its size doubles each time.
    try expectRuntime(it, "let x = (exact \"3/7\"); for i in (range 0 40) { let x = $x * $x }", "*: too large to work with exactly (a fraction past 400000 bits, an expression past 2000 steps or 400 deep, or a step past 2^40 bits); write it out with exact-write and start again from its digits");
    // An expression squared: its steps double each time.
    try expectRuntime(it, "let y = (exact-sqrt 2) + (exact-sqrt 3); for i in (range 0 40) { let y = $y * $y }", "*: too large to work with exactly (a fraction past 400000 bits, an expression past 2000 steps or 400 deep, or a step past 2^40 bits); write it out with exact-write and start again from its digits");
    // An expression grown a step at a time.
    try expectRuntime(it, "let z = (exact 0); for i in (range 2 3000) { let z = $z + (exact-sqrt $i) }", "+: too large to work with exactly (a fraction past 400000 bits, an expression past 2000 steps or 400 deep, or a step past 2^40 bits); write it out with exact-write and start again from its digits");
    // What was written out and started again from is fine.
    try expectOut(it, "let w = (exact-sqrt 2) + (exact-sqrt 3); let w = (exact (exact-write $w 30 | get text | split \"\u{2026}\" | first)); type $w", "exact\n");
}

/// The bytes a heap has out, and the most it had at once.
const CountingHeap = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(c: *CountingHeap) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn note(c: *CountingHeap, old: usize, new: usize) void {
        c.live = c.live - old + new;
        c.peak = @max(c.peak, c.live);
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *CountingHeap = @ptrCast(@alignCast(ctx));
        const p = c.child.rawAlloc(len, al, ra) orelse return null;
        c.note(0, len);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *CountingHeap = @ptrCast(@alignCast(ctx));
        if (!c.child.rawResize(m, al, n, ra)) return false;
        c.note(m.len, n);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *CountingHeap = @ptrCast(@alignCast(ctx));
        const p = c.child.rawRemap(m, al, n, ra) orelse return null;
        c.note(m.len, n);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const c: *CountingHeap = @ptrCast(@alignCast(ctx));
        c.child.rawFree(m, al, ra);
        c.note(m.len, 0);
    }
};

test "exact numbers: a long loop's memory does not grow with its length" {
    // The most memory a loop of exact arithmetic holds at once, for a
    // loop and one ten times as long: each turn's numbers, and each
    // step's scratch, are given back.
    var peaks: [2]usize = undefined;
    for ([_]usize{ 1000, 10000 }, 0..) |n, k| {
        var heap: CountingHeap = .{ .child = std.testing.allocator };
        var line = std.heap.ArenaAllocator.init(heap.allocator());
        defer line.deinit();
        var host: TestHost = .{};
        var it = Interp.init(line.allocator(), heap.allocator(), .{ .ctx = &host, .call = TestHost.call, .signature = TestHost.signature });
        defer it.deinit();
        const src = try std.fmt.allocPrint(std.testing.allocator,
            \\let x = (exact "1/3"); let s = (exact 0); let big = (exact-sqrt 2)
            \\for i in (range 0 {d}) {{
            \\  let s = $s + $x * $i / 7
            \\  let r = ((exact-sqrt 2) * $big > 1) and ($s >= 0)
            \\  let t = (str $s)
            \\}}
            \\$s == (exact {d}) * ({d} - 1) / 42
        , .{ n, n, n });
        defer std.testing.allocator.free(src);
        try expectOut(&it, src, "true\n");
        peaks[k] = heap.peak;
    }
    // The answer itself grows (a few digits), nothing else does.
    try std.testing.expect(peaks[1] < peaks[0] + 64 * 1024);
}

// ------------------------------------------------------- check: tests

fn checkOf(arena: *std.heap.ArenaAllocator, src: []const u8) ![]const Problem {
    return check(arena.allocator(), src);
}

test "check: a refusal says which bytes it is about" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const glued = "let a = $b*2";
    var ps = try checkOf(&arena, glued);
    try std.testing.expectEqual(@as(usize, 1), ps.len);
    try std.testing.expectEqualStrings("*", glued[ps[0].start..ps[0].end]);
    try std.testing.expectEqualStrings("`*` needs a space on each side to be an operator: a * b", ps[0].msg);
    try std.testing.expectEqual(Severity.err, ps[0].severity);
    const unclosed = "echo \"x ${y\"";
    ps = try checkOf(&arena, unclosed);
    try std.testing.expectEqual(@as(usize, 1), ps.len);
    try std.testing.expectEqualStrings("${", unclosed[ps[0].start..ps[0].end]);
    const bare = "echo \"hi $who\"";
    ps = try checkOf(&arena, bare);
    try std.testing.expectEqualStrings("$who", bare[ps[0].start..ps[0].end]);
    // At the end of the text the span is empty, and at the end.
    const open_paren = "ls (a";
    ps = try checkOf(&arena, open_paren);
    try std.testing.expectEqual(@as(usize, 1), ps.len);
    try std.testing.expectEqual(open_paren.len, ps[0].start);
    try std.testing.expectEqual(ps[0].start, ps[0].end);
    try std.testing.expectEqualStrings("')' expected", ps[0].msg);
    // A `}` that closes nothing is refused: it used to end the program
    // there, and what followed it was never read.
    const stray = "echo a\n}\necho b";
    ps = try checkOf(&arena, stray);
    try std.testing.expectEqual(@as(usize, 1), ps.len);
    try std.testing.expectEqualStrings("}", stray[ps[0].start..ps[0].end]);
    // A sound program has nothing to say.
    ps = try checkOf(&arena,
        \\# a unit, a function, a match and a list over lines
        \\def greet [who: string] -> string { "hi ${who}" }
        \\let xs = [
        \\  1, 2,
        \\  3
        \\]
        \\for x in $xs { if $x > 1 { echo (greet "a") } else if $x == 0 { echo z } }
        \\match (ok 1) { ok $v => $v, err _ => 0 }
        \\{ image: medit, give: [{ tag: clip, unit: clipsvc }] }
    );
    try std.testing.expectEqual(@as(usize, 0), ps.len);
}

test "check: one refusal spoils only its own statement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src = "let a = $b*2\necho ok\nif { }\necho fine\nlet x = $y +\necho end";
    const ps = try checkOf(&arena, src);
    try std.testing.expectEqual(@as(usize, 3), ps.len);
    var lines: [3]usize = undefined;
    for (ps, 0..) |p, i| lines[i] = std.mem.count(u8, src[0..p.start], "\n");
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 4 }, &lines);
    // A line inside an open bracket is no place to begin again: the
    // list's own lines are the statement's, and the next is after `]`.
    const list = "let xs = [1, $a*2,\n  $b/2,\n]\nlet y = $z*3";
    const lp = try checkOf(&arena, list);
    try std.testing.expectEqual(@as(usize, 3), lp.len); // `*`, then `/` by the lexer, then `*`
    try std.testing.expectEqualStrings("*", list[lp[0].start..lp[0].end]);
    try std.testing.expectEqualStrings("/", list[lp[1].start..lp[1].end]);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, list[0..lp[2].start], "\n"));
}

test "check: nesting past the bound is refused, not followed off the stack" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]u8{ '(', '[', '{' }) |opener| {
        const deep = try a.alloc(u8, 20_000);
        @memset(deep, opener);
        const ps = try check(a, deep);
        try std.testing.expectEqual(@as(usize, 1), ps.len);
        try std.testing.expect(std.mem.startsWith(u8, ps[0].msg, "this nests more than 64 deep"));
    }
    const nots = try a.alloc(u8, 4 * 5000);
    for (0..5000) |i| @memcpy(nots[i * 4 ..][0..4], "not ");
    try std.testing.expect(std.mem.startsWith(u8, (try check(a, nots))[0].msg, "this nests more than"));
    // The interpreter reads through the same parser: the shell refuses
    // it too, where it used to overflow the stack of the shell's domain.
    var t: TestState = undefined;
    t.start();
    defer t.stop();
    const parens = try a.alloc(u8, 20_000);
    @memset(parens, '(');
    try std.testing.expectError(Error.Syntax, t.it.run(parens));
    try std.testing.expect(std.mem.startsWith(u8, t.it.err_msg, "this nests more than 64 deep"));
    // Inside the bound it is an ordinary program; and what a level of
    // nesting costs in stack, measured, keeps the whole bound inside the
    // 256 KiB a domain is given by default in the build user programs
    // have (ReleaseSafe: 2 KB a level, 128 KB in all); a Debug build
    // costs five times that, and the checker's domain asks for 1 MiB.
    const levels = 60;
    const nested = try std.mem.concat(a, u8, &.{ "(" ** levels, "1", ")" ** levels });
    try expectOut(&t.it, nested, "1\n");
    var p = Parser{ .it = &t.it, .lex = .{ .src = nested } };
    const top_frame = @frameAddress();
    _ = try p.top();
    const per_level = (top_frame - p.low_frame) / levels;
    std.debug.print("\nmshl: a level of nesting costs {d} bytes of stack ({s})\n", .{ per_level, @tagName(@import("builtin").mode) });
    if (@import("builtin").mode == .Debug) {
        try std.testing.expect(per_level * max_nesting < 1024 * 1024);
    } else try std.testing.expect(per_level * max_nesting < 160 * 1024);
}

test "check: a five-thousand-line file is one parse, in bounded memory" {
    const gpa = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    const line_count = 5000;
    for (0..line_count) |i| try src.print(gpa, "ls /data | where size > {d}kb | first {d} # line {d}\n", .{ i, i, i });
    const buf = try gpa.alloc(u8, 16 << 20);
    defer gpa.free(buf);
    var fba = std.heap.FixedBufferAllocator.init(buf);
    // One parse: no problem, tokens read in proportion to the text.
    var it = Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = &check_ctx, .call = checkCall });
    var budget: usize = 16 * src.items.len + 1024;
    var p = Parser{ .it = &it, .lex = .{ .src = src.items }, .budget = &budget };
    _ = try p.top();
    const read = 16 * src.items.len + 1024 - budget;
    std.debug.print("\nmshl: check of {d} bytes read {d} tokens\n", .{ src.items.len, read });
    try std.testing.expect(read < src.items.len / 2);
    fba.reset();
    try std.testing.expectEqual(@as(usize, 0), (try check(fba.allocator(), src.items)).len);
    std.debug.print("mshl: check of {d} bytes used {d} bytes of memory\n", .{ src.items.len, fba.end_index });
    // What the checker's domain must hold for the largest document the
    // Editor keeps (256 KiB): this file is 236 KB.
    try std.testing.expect(fba.end_index < 8 << 20);
    // A refusal in the middle is found at its line, and the rest is read.
    fba.reset();
    // `size>= 2500kb`: a comparison glued to the word before it.
    const mid = std.mem.indexOf(u8, src.items, " > 2500kb").?;
    src.items[mid] = '>';
    src.items[mid + 1] = '=';
    const ps = try check(fba.allocator(), src.items);
    try std.testing.expectEqual(@as(usize, 1), ps.len);
    try std.testing.expectEqual(@as(usize, 2500), std.mem.count(u8, src.items[0..ps[0].start], "\n"));
}

test "check: a text that would take the parser long stops with a warning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var it = Interp.init(arena.allocator(), arena.allocator(), .{ .ctx = &check_ctx, .call = checkCall });
    var budget: usize = 5;
    var p = Parser{ .it = &it, .lex = .{ .src = "echo a b c d e f g h" }, .budget = &budget };
    _ = try p.top();
    try std.testing.expect(p.exhausted);
}

test "highlight: a line inside a list starts with an item, inside a block with a command" {
    const src = "let xs = [\n  one\n  two\n]\nif $a {\n  echo b\n}\necho x";
    var state: LineState = .code;
    var firsts: [8]TokenClass = undefined;
    var depths: [8]u7 = undefined;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| : (n += 1) {
        depths[n] = state.depth;
        var t = LineTokens.init(line, state);
        firsts[n] = (t.next() orelse unreachable).class;
        while (t.next()) |_| {}
        state = t.endState();
    }
    try std.testing.expectEqualSlices(u7, &.{ 0, 1, 1, 1, 0, 1, 1, 0 }, depths[0..n]);
    try std.testing.expectEqualSlices(TokenClass, &.{ .keyword, .plain, .plain, .punct, .keyword, .command, .punct, .command }, firsts[0..n]);
    try std.testing.expect(state.top());
    // The lexer's refusals are marked as such.
    var t = LineTokens.init("echo $a*2 \"${x\"", .code);
    var refused: usize = 0;
    while (t.next()) |s| refused += @intFromBool(s.refused);
    try std.testing.expectEqual(@as(usize, 2), refused);
}

test "check: whatever it is handed, it answers (random text and broken programs)" {
    // The checker is its own domain so that a fault costs nothing, but a
    // fault is still a bug: every text is answered, never a crash. Random
    // strings over msh's own punctuation, and a sound program cut and
    // spliced at random places.
    var prng = std.Random.DefaultPrng.init(0x6d7368);
    const r = prng.random();
    const alphabet = "()[]{}\"'$#|;,:=<>!?+-*/%.\\\n \tabcxyz019_${}letdefifmatchfnokerr";
    const sound =
        \\def f [a: int, b] -> int { if $a > 1 { $a * 2 } else { -$a } }
        \\let xs = [1, 2.5, "s ${x}", { k: v, n: [3] }]
        \\for x in $xs { match $x { ok $v => $v, [$h, ..$t] => $h, { k } => 0, _ => nothing } }
        \\ls /bin | where size > 4kb | sort-by name | first 3 > out.txt
        \\let s: shape = shape { a: int | string, b: [ok int] }
        \\while not true and false or (1 bit-and 2) == 0 { try { f 1 }? }
    ;
    var buf: [512]u8 = undefined;
    for (0..3000) |round| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const n = r.uintLessThan(usize, buf.len);
        if (round % 2 == 0) {
            for (buf[0..n]) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        } else {
            // A piece of the sound program, a few bytes changed.
            const from = r.uintLessThan(usize, sound.len);
            const len = @min(n, sound.len - from);
            @memcpy(buf[0..len], sound[from..][0..len]);
            for (0..r.uintLessThan(usize, 4)) |_| if (len > 0) {
                buf[r.uintLessThan(usize, len)] = alphabet[r.uintLessThan(usize, alphabet.len)];
            };
            const ps = try check(arena.allocator(), buf[0..len]);
            for (ps) |p| try std.testing.expect(p.start <= p.end and p.end <= len);
            continue;
        }
        const ps = try check(arena.allocator(), buf[0..n]);
        for (ps) |p| try std.testing.expect(p.start <= p.end and p.end <= n);
        try std.testing.expect(ps.len <= max_problems);
    }
    // The sound program is sound.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ps = try check(arena.allocator(), sound);
    for (ps) |p| std.debug.print("unexpected: {s} at {d}\n", .{ p.msg, p.start });
    try std.testing.expectEqual(@as(usize, 0), ps.len);
}
