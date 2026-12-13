//! Completion for msh: given a text and a byte offset in it, what could
//! be written there, each with what kind of thing it is and a line
//! saying what it does. One library for every place msh is written:
//! the Editor (through its checker's domain, `user/mshcheck.zig`), the
//! shell's line editor and the language server (`tools/mshls.zig`).
//!
//! What it knows and where each comes from, so nothing is a second list:
//!   * the language's own words (`let`, `if`, `match` ...) and every
//!     command with its family and summary: `cmdindex.zig`, written by
//!     `zig build cmdref` from docs/commands/ and docs/msh.md's table;
//!   * names in scope at the offset (`let`, `def`, parameters, `for`,
//!     match patterns, and the implicit `$it`, `$in` ...): read here
//!     from mshl's own lexer (`LineTokens`), never from a full parse,
//!     because the line being typed is almost never a whole program and
//!     a parse that stops at the first refusal would know nothing;
//!   * programs on the store: handed in by the caller (`Options.programs`),
//!     who holds the capability that lists them;
//!   * names a shell's session holds (`def`s and `let`s typed on earlier
//!     lines, in its interpreter): handed in by the shell
//!     (`Options.session`, from `mshl.Interp.sessionNames`).
//!
//! A unit file completes from its own table (`unit`, given
//! shared/units.zig): the keys of the record the cursor is in (a give's
//! inside a give) and the words a key takes (tags, images, grants,
//! booleans), each with the table's line. Record fields after `$r.` are
//! a seam (`Context.field` is never answered yet).
//!
//! The data types and the ranking need no lexer and are plain
//! declarations; the analysis is `For(mshl)`, made for whichever copy of
//! the interpreter the caller has (lib/lib.zig's, or the host tools'
//! module), since one file may belong to only one module.

const std = @import("std");
pub const index = @import("cmdindex.zig");

pub const Kind = enum(u8) {
    /// One of the language's own words that is no command: `let`, `if`.
    keyword = 0,
    /// A command of the language itself: works in any script.
    builtin = 1,
    /// A command a program supplies (files, the network, ...).
    command = 2,
    /// A function the text defines with `def`.
    function = 3,
    /// A name in scope: `$name`.
    variable = 4,
    /// A program (or module) on a store, for `run` and `use`.
    program = 5,
    /// A unit file's key (a record's, after `$r.`, is not offered yet).
    key = 6,
    /// One of the words a unit file's key takes: a tag, an image, a
    /// grant, `true`.
    value = 7,

    pub fn word(k: Kind) []const u8 {
        return switch (k) {
            .keyword => "keyword",
            .builtin => "builtin",
            .command => "command",
            .function => "function",
            .variable => "variable",
            .program => "program",
            .key => "key",
            .value => "value",
        };
    }
};

/// No family: a candidate that is not a command.
pub const no_family: u8 = 0xff;

pub const Candidate = struct {
    label: []const u8,
    kind: Kind,
    /// A command's family (`index.families`), or `no_family`.
    family: u8 = no_family,
    /// One line: a command's summary, a name's binding.
    doc: []const u8 = "",
};

/// What the word at the offset is.
pub const Context = enum(u8) {
    /// Nothing to complete: inside a comment or a string, a name being
    /// bound (`let na`), a number, a path.
    none = 0,
    /// Where a stage starts: a command, a function, a keyword.
    command = 1,
    /// After `$` (or inside `${`): a name in scope.
    variable = 2,
    /// The first word after `run` or `use`: a program on a store.
    program = 3,
    /// Any other argument. Nothing is offered there yet.
    argument = 4,
    /// After `$name.`: a record's field. The seam; not answered yet.
    field = 5,
    /// In a unit file, where a key goes.
    key = 6,
    /// In a unit file, a key's value (or an item of its list).
    value = 7,
};

pub const Program = struct {
    name: []const u8,
    /// In the user's own store (img/ in the home), not the system's.
    own: bool = false,
};

/// Which commands a host has: the shell runs only the families it was
/// built with, and says so here. Builtins and keywords are always kept.
pub const Filter = struct {
    ctx: *const anyopaque,
    has: *const fn (ctx: *const anyopaque, name: []const u8) bool,
};

/// A name a shell's session has bound (`mshl.Interp.sessionNames`): what
/// the text being completed cannot show, since it was typed lines ago.
pub const Session = struct {
    name: []const u8,
    /// Its value is a function: offered where a command goes too.
    function: bool = false,
};

pub const Options = struct {
    programs: []const Program = &.{},
    /// The names the session holds (the shell's; empty elsewhere).
    session: []const Session = &.{},
    filter: ?Filter = null,
    /// At most this many candidates are kept (the best, by `narrow`'s
    /// order); `Result.total` says how many matched.
    max: usize = 512,
};

pub const Result = struct {
    context: Context = .none,
    /// The bytes a chosen label replaces: the whole word at the offset
    /// (from its start to its end, past the offset when it is inside the
    /// word), less a leading `$`.
    start: usize = 0,
    end: usize = 0,
    /// What of the word is before the offset: what the list matches.
    prefix: []const u8 = "",
    items: []Candidate = &.{},
    total: usize = 0,
};

/// The names a block or a function is handed without declaring them,
/// and what each is (DESIGN, "msh"; mshlint and mshls show the same).
pub const Implicit = struct { name: []const u8, doc: []const u8 };
pub const implicit_names = [_]Implicit{
    .{ .name = "it", .doc = "the item a block argument is called with (a row, under `where`)" },
    .{ .name = "in", .doc = "the pipeline's input to this stage or script" },
    .{ .name = "acc", .doc = "the accumulator, in a `reduce` block" },
    .{ .name = "req", .doc = "the request record `serve` calls a handler with" },
};
/// Bound for a whole script by whatever runs it: the words after the
/// script's path (user/mshrun.zig; empty at a prompt's `source`).
pub const script_names = [_]Implicit{
    .{ .name = "args", .doc = "the words after the script's path" },
};

pub fn implicitDoc(name: []const u8) ?[]const u8 {
    for (implicit_names ++ script_names) |i| if (std.mem.eql(u8, i.name, name)) return i.doc;
    return null;
}

fn has(items: []const Candidate, label: []const u8) bool {
    for (items) |c| if (std.mem.eql(u8, c.label, label)) return true;
    return false;
}

/// A command's entry in the index, by name.
pub fn command(name: []const u8) ?*const index.Entry {
    for (&index.commands) |*e| if (std.mem.eql(u8, e.name, name)) return e;
    return null;
}

/// One of the language's words that is not a command, by name.
pub fn form(name: []const u8) ?*const index.Form {
    for (&index.forms) |*f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

/// A form's line: its summary, or its kind when the table says none.
pub fn formDoc(f: *const index.Form) []const u8 {
    return if (f.summary.len > 0) f.summary else f.kind;
}

/// May `ch` be part of a name being completed?
pub fn isWordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-';
}

/// How well `label` answers `prefix`: 0 not at all; 3 it starts with
/// it exactly; 2 ignoring case; 1 a `-` part of it does (`by` finds
/// `sort-by`). An empty prefix matches everything at 3.
pub fn matchScore(label: []const u8, prefix: []const u8) u8 {
    if (prefix.len > label.len) return 0;
    if (std.mem.startsWith(u8, label, prefix)) return 3;
    if (std.ascii.startsWithIgnoreCase(label, prefix)) return 2;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, label, i, '-')) |dash| {
        if (std.ascii.startsWithIgnoreCase(label[dash + 1 ..], prefix)) return 1;
        i = dash + 1;
    }
    return 0;
}

/// Where a kind comes in a list, for candidates that match equally
/// well: what the text itself made first, then the language, then
/// what programs supply.
pub fn rank(k: Kind) u8 {
    return switch (k) {
        .variable => 0,
        .function => 1,
        .keyword => 2,
        .builtin => 3,
        .command => 4,
        .program => 5,
        .key => 6,
        .value => 7,
    };
}

fn before(prefix: []const u8, x: Candidate, y: Candidate) bool {
    const sx = matchScore(x.label, prefix);
    const sy = matchScore(y.label, prefix);
    if (sx != sy) return sx > sy;
    // A label that is the word itself first: what was typed is there.
    const ex = x.label.len == prefix.len;
    const ey = y.label.len == prefix.len;
    if (ex != ey) return ex;
    if (rank(x.kind) != rank(y.kind)) return rank(x.kind) < rank(y.kind);
    return std.mem.order(u8, x.label, y.label) == .lt;
}

/// Keep the candidates that match `prefix` and put them in order: how
/// well they match, then kind (`rank`), then by name. In place; the
/// kept ones are the front of `items`. What the Editor does again as a
/// word grows, with no new request: comparing bytes, nothing parsed.
pub fn narrow(items: []Candidate, prefix: []const u8) []Candidate {
    var n: usize = 0;
    for (items) |c| {
        if (matchScore(c.label, prefix) == 0) continue;
        items[n] = c;
        n += 1;
    }
    std.sort.pdq(Candidate, items[0..n], prefix, before);
    return items[0..n];
}

/// What a binding is, for its line in a list.
pub const BindKind = enum { let, def, param, for_, pattern, implicit };

/// The analysis, for the copy of the interpreter the caller has.
pub fn For(comptime mshl: type) type {
    return struct {
        pub const Binding = struct {
            name: []const u8,
            kind: BindKind,
            /// The scope it is bound in (an index into `scopes`).
            scope: u32,
            /// Visible from here (a `let` from the end of its statement,
            /// a parameter from its function's start).
            at: usize,
            /// Where the statement that binds it starts (`let`, `def`,
            /// `for`, the pattern), for its line; 0 for an implicit name.
            stmt: usize = 0,
            name_start: usize = 0,
        };

        pub const ScopeKind = enum { top, function, block_fn };

        pub const Scope = struct {
            parent: ?u32,
            kind: ScopeKind,
            start: usize,
            /// One past its closing brace; the text's end + 1 if never closed.
            end: usize,
        };

        pub const Analysis = struct {
            src: []const u8,
            scopes: []Scope,
            bindings: []Binding,

            /// The innermost scope holding a byte offset.
            pub fn scopeAt(an: *const Analysis, at: usize) u32 {
                var best: u32 = 0;
                for (an.scopes, 0..) |s, i| {
                    if (at > s.start and at < s.end and s.start >= an.scopes[best].start) best = @intCast(i);
                }
                return best;
            }

            /// The names visible at a byte offset, innermost scope first,
            /// each once (an inner binding hides an outer one).
            pub fn visible(an: *const Analysis, a: std.mem.Allocator, at: usize) error{OutOfMemory}![]const Binding {
                var out: std.ArrayList(Binding) = .empty;
                var cur: ?u32 = an.scopeAt(at);
                while (cur) |sc| : (cur = an.scopes[sc].parent) {
                    // Latest first within a scope, so a name bound twice
                    // shows its nearest binding.
                    var i = an.bindings.len;
                    names: while (i > 0) {
                        i -= 1;
                        const b = an.bindings[i];
                        if (b.scope != sc or b.at > at) continue;
                        for (out.items) |seen| if (std.mem.eql(u8, seen.name, b.name)) continue :names;
                        try out.append(a, b);
                    }
                }
                return out.items;
            }

            /// A binding's line: the statement that binds it, to its line's
            /// end; an implicit name's meaning.
            pub fn describe(an: *const Analysis, b: Binding) []const u8 {
                if (b.kind == .implicit) return implicitDoc(b.name) orelse "";
                if (b.kind == .param) return "a parameter";
                const rest = an.src[@min(b.stmt, an.src.len)..];
                const eol = std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len;
                const line = std.mem.trim(u8, rest[0..eol], " \t");
                // A `def` is shown to its body's brace.
                if (b.kind == .def) if (std.mem.indexOfScalar(u8, line, '{')) |brace| return std.mem.trimEnd(u8, line[0..brace], " ");
                return line;
            }
        };

        /// A token of the whole text: a span of one line's, made absolute.
        const Tok = struct {
            start: usize,
            end: usize,
            class: mshl.TokenClass,
            /// The first token on its line.
            line_first: bool,
        };

        /// Every token of a text, line by line, carrying what a line
        /// break carries (inside a string, the brackets open).
        const Tokens = struct {
            src: []const u8,
            line_start: usize = 0,
            line_end: usize = 0,
            next_line: usize = 0,
            lt: mshl.LineTokens = undefined,
            state: mshl.LineState = .code,
            started: bool = false,
            first: bool = true,

            fn openLine(t: *Tokens) bool {
                if (t.started) {
                    t.state = t.lt.endState();
                    if (t.next_line > t.src.len) return false;
                }
                t.started = true;
                t.line_start = t.next_line;
                if (t.line_start > t.src.len) return false;
                const rest = t.src[t.line_start..];
                const brk = std.mem.indexOfAny(u8, rest, "\r\n");
                t.line_end = t.line_start + (brk orelse rest.len);
                t.next_line = if (brk) |b| blk: {
                    const at = t.line_start + b;
                    break :blk if (t.src[at] == '\r' and at + 1 < t.src.len and t.src[at + 1] == '\n') at + 2 else at + 1;
                } else t.src.len + 1;
                t.lt = mshl.LineTokens.init(t.src[t.line_start..t.line_end], t.state);
                t.first = true;
                return true;
            }

            /// The next token, or null at the text's end. `brk` is set
            /// when a line break came before it.
            fn next(t: *Tokens, brk: *bool) ?Tok {
                brk.* = false;
                if (!t.started and !t.openLine()) return null;
                while (true) {
                    if (t.lt.next()) |s| {
                        const first = t.first;
                        t.first = false;
                        return .{ .start = t.line_start + s.start, .end = t.line_start + s.end, .class = s.class, .line_first = first };
                    }
                    if (!t.openLine()) return null;
                    brk.* = true;
                }
            }
        };

        fn isWordTok(class: mshl.TokenClass) bool {
            return switch (class) {
                .plain, .command, .keyword, .variable, .key => true,
                else => false,
            };
        }

        const Open = struct {
            ch: u8,
            scope: ?u32 = null,
            /// A `match`'s block: its arms' patterns bind.
            arms: bool = false,
        };

        /// The scopes and bindings of a text, from its tokens. It never
        /// fails on what it reads: a brace that closes nothing is passed
        /// over, one never closed runs to the end.
        pub fn analyze(a: std.mem.Allocator, src: []const u8) error{OutOfMemory}!Analysis {
            var scopes: std.ArrayList(Scope) = .empty;
            var bindings: std.ArrayList(Binding) = .empty;
            try scopes.append(a, .{ .parent = null, .kind = .top, .start = 0, .end = src.len + 1 });
            for (implicit_names[1..2] ++ script_names) |i| try bindings.append(a, .{ .name = i.name, .kind = .implicit, .scope = 0, .at = 0 });

            var stack: std.ArrayList(Open) = .empty;
            var t: Tokens = .{ .src = src };
            var brk = false;
            // What the last token was, and the stage's first word.
            var prev: ?Tok = null;
            var stage_start = true;
            var stage_word: []const u8 = "";
            // `def NAME` / `fn` seen: a `[` next is its parameters, and
            // the `{` after them its body.
            var want_params = false;
            var params_depth: ?usize = null;
            var param_next = false;
            var params: std.ArrayList(Binding) = .empty;
            var want_body = false;
            // A word after `let`/`for` names a binding.
            var binding_next: ?BindKind = null;
            var bind_stmt: usize = 0;
            // `let`s waiting for their statement's end.
            var pending: std.ArrayList(struct { index: usize, depth: usize }) = .empty;
            // In a match block, before an arm's `=>`.
            var in_pattern = false;

            while (t.next(&brk)) |tok| {
                const text = src[tok.start..tok.end];
                if (brk) {
                    // A line ends a statement where no bracket is left open.
                    var k: usize = 0;
                    while (k < pending.items.len) {
                        if (pending.items[k].depth >= stack.items.len) {
                            bindings.items[pending.items[k].index].at = tok.start;
                            _ = pending.swapRemove(k);
                        } else k += 1;
                    }
                    if (!t.state.inList()) stage_start = true;
                    if (stack.items.len > 0 and stack.items[stack.items.len - 1].arms) in_pattern = true;
                }
                const scope: u32 = blk: {
                    var i = stack.items.len;
                    while (i > 0) {
                        i -= 1;
                        if (stack.items[i].scope) |s| break :blk s;
                    }
                    break :blk 0;
                };
                var opens_stage = false;
                switch (tok.class) {
                    .punct, .operator => {
                        const ch = text[0];
                        if (ch == '{' or ch == '(' or ch == '[') {
                            var o: Open = .{ .ch = ch };
                            if (ch == '[' and want_params and params_depth == null) {
                                params_depth = stack.items.len + 1;
                                param_next = true;
                                want_params = false;
                            } else if (ch == '{') {
                                if (want_body) {
                                    const s: u32 = @intCast(scopes.items.len);
                                    try scopes.append(a, .{ .parent = scope, .kind = .function, .start = tok.start, .end = src.len + 1 });
                                    try bindings.append(a, .{ .name = "in", .kind = .implicit, .scope = s, .at = tok.start });
                                    for (params.items) |p| {
                                        var b = p;
                                        b.scope = s;
                                        b.at = tok.start;
                                        try bindings.append(a, b);
                                    }
                                    params.clearRetainingCapacity();
                                    want_body = false;
                                    want_params = false;
                                    o.scope = s;
                                } else if (isControl(stage_word) or (prev != null and prev.?.class == .operator and std.mem.eql(u8, src[prev.?.start..prev.?.end], "=>")) or
                                    (prev != null and prev.?.class == .key))
                                {
                                    // A block of `if`, `for`, `while`, `match`,
                                    // `try`, an arm's body or a record: what it
                                    // binds lands in the enclosing frame.
                                    if (std.mem.eql(u8, stage_word, "match") and !anyArms(stack.items)) {
                                        o.arms = true;
                                        in_pattern = true;
                                    }
                                } else {
                                    // A block standing as an argument (`map {
                                    // $it * 2 }`) is a function of its own.
                                    const s: u32 = @intCast(scopes.items.len);
                                    try scopes.append(a, .{ .parent = scope, .kind = .block_fn, .start = tok.start, .end = src.len + 1 });
                                    for (implicit_names) |i| try bindings.append(a, .{ .name = i.name, .kind = .implicit, .scope = s, .at = tok.start });
                                    o.scope = s;
                                }
                            }
                            try stack.append(a, o);
                            if (ch != '[') opens_stage = true;
                        } else if (ch == '}' or ch == ')' or ch == ']') {
                            if (stack.items.len > 0) {
                                const o = stack.pop().?;
                                if (o.scope) |s| scopes.items[s].end = tok.end;
                                if (o.arms) in_pattern = false;
                                if (params_depth) |d| if (stack.items.len + 1 == d and ch == ']') {
                                    params_depth = null;
                                    want_body = true;
                                };
                                // A statement may end at its closing bracket.
                                var k: usize = 0;
                                while (k < pending.items.len) {
                                    if (pending.items[k].depth > stack.items.len) {
                                        bindings.items[pending.items[k].index].at = tok.end;
                                        _ = pending.swapRemove(k);
                                    } else k += 1;
                                }
                            }
                        } else if (ch == ',' or ch == ';') {
                            if (params_depth) |d| if (d == stack.items.len) {
                                param_next = true;
                            };
                            if (ch == ';') {
                                var k: usize = 0;
                                while (k < pending.items.len) {
                                    if (pending.items[k].depth >= stack.items.len) {
                                        bindings.items[pending.items[k].index].at = tok.end;
                                        _ = pending.swapRemove(k);
                                    } else k += 1;
                                }
                                opens_stage = true;
                            }
                            if (stack.items.len > 0 and stack.items[stack.items.len - 1].arms) in_pattern = true;
                        } else if (std.mem.eql(u8, text, "=>")) {
                            in_pattern = false;
                            opens_stage = true;
                        } else if (std.mem.eql(u8, text, "|")) {
                            // A pattern's `|` joins alternatives; a stage's
                            // starts a new stage.
                            if (!in_pattern) opens_stage = true;
                        }
                    },
                    else => {},
                }
                if (isWordTok(tok.class)) {
                    const word = if (tok.class == .key) text[0 .. text.len - 1] else text;
                    if (params_depth) |d| {
                        if (param_next and d == stack.items.len) {
                            const name = if (word.len > 0 and word[0] == '$') word[1..] else word;
                            if (name.len > 0) try params.append(a, .{ .name = name, .kind = .param, .scope = 0, .at = 0, .stmt = tok.start, .name_start = tok.start });
                        }
                        param_next = false;
                    } else if (binding_next) |bk| {
                        if (word.len > 0 and word[0] != '$') {
                            try bindings.append(a, .{ .name = word, .kind = bk, .scope = scope, .at = if (bk == .let) src.len + 1 else tok.end, .stmt = bind_stmt, .name_start = tok.start });
                            if (bk == .let) try pending.append(a, .{ .index = bindings.items.len - 1, .depth = stack.items.len });
                        }
                        binding_next = null;
                    } else if (tok.class == .keyword and (std.mem.eql(u8, word, "let") or std.mem.eql(u8, word, "for"))) {
                        binding_next = if (word[0] == 'l') .let else .for_;
                        bind_stmt = tok.start;
                    } else if (tok.class == .keyword and std.mem.eql(u8, word, "fn")) {
                        want_params = true;
                    } else if (prev != null and prev.?.class == .keyword and std.mem.eql(u8, src[prev.?.start..prev.?.end], "def")) {
                        // A def is visible in all of its frame: a function
                        // defined below may still be called from above it,
                        // once the script runs that far.
                        try bindings.append(a, .{ .name = word, .kind = .def, .scope = scope, .at = scopes.items[scope].start, .stmt = prev.?.start, .name_start = tok.start });
                        want_params = true;
                        want_body = true;
                    } else if (in_pattern and tok.class == .variable and word.len > 1 and word[0] == '$') {
                        try bindings.append(a, .{ .name = word[1..], .kind = .pattern, .scope = scope, .at = tok.end, .stmt = tok.start, .name_start = tok.start + 1 });
                    }
                    if (stage_start) stage_word = word;
                    if (tok.class == .keyword and (std.mem.eql(u8, word, "else") or std.mem.eql(u8, word, "try"))) {
                        opens_stage = true;
                        stage_word = word;
                    }
                }
                stage_start = opens_stage;
                prev = tok;
            }
            return .{ .src = src, .scopes = scopes.items, .bindings = bindings.items };
        }

        fn isControl(w: []const u8) bool {
            for ([_][]const u8{ "if", "else", "for", "while", "match", "try" }) |c| if (std.mem.eql(u8, w, c)) return true;
            return false;
        }

        fn anyArms(stack: []const Open) bool {
            return stack.len > 0 and stack[stack.len - 1].arms;
        }

        pub const Where = struct {
            context: Context,
            start: usize,
            end: usize,
            prefix: []const u8,
        };

        /// How the line starting at `line_begin` begins: what the lines
        /// above leave open (a string, brackets).
        fn stateAt(src: []const u8, line_begin: usize) mshl.LineState {
            var state: mshl.LineState = .code;
            var i: usize = 0;
            while (i < line_begin) {
                const rest = src[i..line_begin];
                const brk = std.mem.indexOfAny(u8, rest, "\r\n") orelse break;
                var lt = mshl.LineTokens.init(rest[0..brk], state);
                while (lt.next()) |_| {}
                state = lt.endState();
                i += brk + 1;
                if (src[i - 1] == '\r' and i < line_begin and src[i] == '\n') i += 1;
            }
            return state;
        }

        /// What the word at `cursor` is, and its bytes. Only the cursor's
        /// line is read for it (a line's first word starts a stage, as
        /// the lexer and the colouring take it), from the state the lines
        /// above leave it in.
        pub fn contextAt(src: []const u8, cursor_in: usize) Where {
            const cursor = @min(cursor_in, src.len);
            var line_begin = cursor;
            while (line_begin > 0 and src[line_begin - 1] != '\n' and src[line_begin - 1] != '\r') line_begin -= 1;
            const line_end = cursor + (std.mem.indexOfAny(u8, src[cursor..], "\r\n") orelse src.len - cursor);
            const state = stateAt(src, line_begin);
            var lt = mshl.LineTokens.init(src[line_begin..line_end], state);
            const rc = cursor - line_begin;
            var stage = !state.inList();
            var prev: ?Tok = null;
            var at: ?Tok = null;
            while (lt.next()) |s| {
                if (s.start >= rc) break;
                const tok: Tok = .{ .start = line_begin + s.start, .end = line_begin + s.end, .class = s.class, .line_first = prev == null };
                if (rc <= s.end) {
                    at = tok;
                    break;
                }
                prev = tok;
                stage = opensStage(tok, src[tok.start..tok.end]);
            }
            const tok = at orelse {
                // No token under the cursor: an empty word after a space,
                // an opener or the line's start; or just inside a `${`.
                if (cursor >= line_begin + 2 and src[cursor - 1] == '{' and src[cursor - 2] == '$') return .{ .context = .variable, .start = cursor, .end = wordEnd(src, cursor), .prefix = "" };
                if (cursor > line_begin and !std.ascii.isWhitespace(src[cursor - 1]) and !isOpener(src[cursor - 1])) return none(cursor);
                const ctx: Context = if (stage) .command else if (programWord(src, prev)) .program else .argument;
                return .{ .context = ctx, .start = cursor, .end = cursor, .prefix = "" };
            };
            const text = src[tok.start..tok.end];
            switch (tok.class) {
                .variable => {
                    if (text.len == 0 or text[0] != '$') {
                        // A name inside `${...}` in a string; anything
                        // else is a name being bound (`let na`).
                        if (tok.start >= 2 and src[tok.start - 1] == '{' and src[tok.start - 2] == '$') return wordAt(src, .variable, tok.start, tok.end, cursor);
                        return none(cursor);
                    }
                    const name = src[tok.start + 1 .. cursor];
                    if (std.mem.indexOfScalar(u8, name, '.') != null) return .{ .context = .field, .start = cursor, .end = cursor, .prefix = "" };
                    for (name) |ch| if (!isWordByte(ch)) return none(cursor);
                    return wordAt(src, .variable, tok.start + 1, tok.end, cursor);
                },
                .command, .plain, .keyword => {
                    // `$r.na`: the field after a variable.
                    if (text[0] == '.' and prev != null and prev.?.class == .variable and prev.?.end == tok.start) return .{ .context = .field, .start = cursor, .end = cursor, .prefix = "" };
                    if (prev) |p| {
                        const pt = src[p.start..p.end];
                        if (p.class == .keyword and (std.mem.eql(u8, pt, "def") or std.mem.eql(u8, pt, "let") or std.mem.eql(u8, pt, "for"))) return none(cursor);
                    }
                    for (src[tok.start..cursor]) |ch| if (!isWordByte(ch)) return none(cursor);
                    if (tok.class == .command or (tok.class == .keyword and stage)) return wordAt(src, .command, tok.start, tok.end, cursor);
                    if (programWord(src, prev)) return wordAt(src, .program, tok.start, tok.end, cursor);
                    return wordAt(src, .argument, tok.start, tok.end, cursor);
                },
                // Just inside a string's `${`: the name to come.
                .interp => if (std.mem.eql(u8, text, "${") and cursor == tok.end) return .{ .context = .variable, .start = cursor, .end = wordEnd(src, cursor), .prefix = "" } else return none(cursor),
                else => return none(cursor),
            }
        }

        fn none(cursor: usize) Where {
            return .{ .context = .none, .start = cursor, .end = cursor, .prefix = "" };
        }

        fn wordAt(src: []const u8, ctx: Context, start: usize, end_in: usize, cursor: usize) Where {
            var end = end_in;
            // Only the name's bytes are replaced.
            var i = cursor;
            while (i < end and isWordByte(src[i])) i += 1;
            end = i;
            return .{ .context = ctx, .start = start, .end = end, .prefix = src[start..cursor] };
        }

        fn wordEnd(src: []const u8, from: usize) usize {
            var i = from;
            while (i < src.len and isWordByte(src[i])) i += 1;
            return i;
        }

        fn isOpener(ch: u8) bool {
            return ch == '(' or ch == '{' or ch == '|' or ch == ';' or ch == '[';
        }

        fn opensStage(tok: Tok, text: []const u8) bool {
            return switch (tok.class) {
                .punct => text[0] == '(' or text[0] == '{' or text[0] == ';',
                .operator => std.mem.eql(u8, text, "|") or std.mem.eql(u8, text, "=>"),
                .keyword => std.mem.eql(u8, text, "else") or std.mem.eql(u8, text, "try"),
                else => false,
            };
        }

        /// Is `p` the word `run` or `use` where a stage starts? Then the
        /// word after it names a program.
        fn programWord(src: []const u8, p: ?Tok) bool {
            const tok = p orelse return false;
            if (tok.class != .command) return false;
            const w = src[tok.start..tok.end];
            return std.mem.eql(u8, w, "run") or std.mem.eql(u8, w, "use");
        }

        /// The candidates for the word at `cursor` in `src`, best first.
        /// Everything is in `a` (an arena: nothing is freed piecemeal).
        pub fn complete(a: std.mem.Allocator, src: []const u8, cursor: usize, opts: Options) error{OutOfMemory}!Result {
            const where = contextAt(src, cursor);
            var out: std.ArrayList(Candidate) = .empty;
            switch (where.context) {
                .none, .argument, .field, .key, .value => {},
                .variable => {
                    const an = try analyze(a, src);
                    for (try an.visible(a, cursor)) |b| {
                        if (b.kind == .def) continue; // called by name, not `$`
                        try out.append(a, .{ .label = b.name, .kind = .variable, .doc = an.describe(b) });
                    }
                    for (opts.session) |sn| if (!has(out.items, sn.name)) {
                        try out.append(a, .{ .label = sn.name, .kind = .variable, .doc = "bound in this session" });
                    };
                },
                .command => {
                    const an = try analyze(a, src);
                    for (try an.visible(a, cursor)) |b| {
                        if (b.kind != .def) continue;
                        try out.append(a, .{ .label = b.name, .kind = .function, .doc = an.describe(b) });
                    }
                    for (opts.session) |sn| if (sn.function and !has(out.items, sn.name)) {
                        try out.append(a, .{ .label = sn.name, .kind = .function, .doc = "a function of this session" });
                    };
                    for (&index.forms) |*f| {
                        // Operators and literals do not start a stage;
                        // `not` does.
                        const starts = !std.mem.eql(u8, f.kind, "operator") and !std.mem.eql(u8, f.kind, "literal");
                        if (!starts and !std.mem.eql(u8, f.name, "not")) continue;
                        if (std.mem.eql(u8, f.name, "in")) continue;
                        try out.append(a, .{ .label = f.name, .kind = .keyword, .doc = formDoc(f) });
                    }
                    for (&index.commands) |*e| {
                        const builtin = e.family == 0;
                        if (!builtin) if (opts.filter) |flt| if (!flt.has(flt.ctx, e.name)) continue;
                        try out.append(a, .{ .label = e.name, .kind = if (builtin) .builtin else .command, .family = e.family, .doc = e.summary });
                    }
                },
                .program => {
                    for (opts.programs) |p| {
                        var dup = false;
                        for (out.items) |c| if (std.mem.eql(u8, c.label, p.name)) {
                            dup = true;
                        };
                        if (dup) continue; // the user's own comes first and hides the system's
                        try out.append(a, .{ .label = p.name, .kind = .program, .doc = if (p.own) "a program in your store (img/)" else "a program on the system store" });
                    }
                },
            }
            const kept = narrow(out.items, where.prefix);
            return .{
                .context = where.context,
                .start = where.start,
                .end = where.end,
                .prefix = where.prefix,
                .items = kept[0..@min(kept.len, opts.max)],
                .total = kept.len,
            };
        }

        /// What could be written at `cursor` in a unit file: a key of the
        /// record it is in, or a word of the key whose value it is, from
        /// `Table` (shared/units.zig, handed in: this library imports no
        /// shared module). Keys the record already has are not offered.
        pub fn unit(a: std.mem.Allocator, src: []const u8, cursor: usize, comptime Table: type, opts: Options) error{OutOfMemory}!Result {
            const place = Table.Reader(mshl).placeAt(src, cursor);
            var out: std.ArrayList(Candidate) = .empty;
            var context: Context = .none;
            switch (place.what) {
                .none => {},
                .key => if (place.shape) |shape| {
                    context = .key;
                    keys: for (shape.keys) |k| {
                        for (place.present[0..place.npresent]) |p| if (std.mem.eql(u8, p, k.name)) continue :keys;
                        try out.append(a, .{ .label = k.name, .kind = .key, .doc = k.summary });
                    }
                },
                .value => if (place.key) |k| {
                    context = .value;
                    const kind = k.kind.item();
                    if (kind == .boolean or kind == .number_or_boolean or kind == .boolean_or_string) {
                        for (Table.booleans.words) |w| {
                            if (kind != .boolean and std.mem.eql(u8, w.name, "false")) continue;
                            try out.append(a, .{ .label = w.name, .kind = .value, .doc = w.doc });
                        }
                    }
                    if (k.words) |set| for (set.words) |w| try out.append(a, .{ .label = w.name, .kind = .value, .doc = if (w.doc.len > 0) w.doc else set.what });
                },
            }
            const prefix = src[place.start..@min(@max(cursor, place.start), src.len)];
            const kept = narrow(out.items, prefix);
            return .{
                .context = context,
                .start = place.start,
                .end = place.end,
                .prefix = prefix,
                .items = kept[0..@min(kept.len, opts.max)],
                .total = kept.len,
            };
        }
    };
}
