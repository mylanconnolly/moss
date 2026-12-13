//! The lint library's tests (lib/lint.zig), apart from it so that it
//! imports no copy of the interpreter of its own: the host tools build it
//! beside their own module of lib/mshl.zig.

const std = @import("std");
const lint = @import("lint.zig");
const mshl = @import("mshl.zig");
const L = lint.For(mshl);

fn lineCol(src: []const u8, at: usize) struct { line: usize, col: usize } {
    var line: usize = 1;
    var col: usize = 1;
    for (src[0..@min(at, src.len)]) |ch| {
        if (ch == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    return .{ .line = line, .col = col };
}

/// The problems as `line:col: message`, one a line.
fn render(a: std.mem.Allocator, src: []const u8, problems: []const lint.Problem) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for (problems) |p| {
        const lc = lineCol(src, p.start);
        try out.writer.print("{d}:{d}: {s}\n", .{ lc.line, lc.col, p.msg });
    }
    return out.written();
}

fn expectProblemsWith(src: []const u8, opts: lint.Options, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const problems = try L.lint(a, src, opts);
    var want: std.Io.Writer.Allocating = .init(a);
    for (expected) |e| try want.writer.print("{s}\n", .{e});
    try std.testing.expectEqualStrings(want.written(), try render(a, src, problems));
}

fn expectProblems(src: []const u8, expected: []const []const u8) !void {
    return expectProblemsWith(src, .{ .path = "test.msh" }, expected);
}

/// The rule of each problem, in order.
fn expectRules(src: []const u8, expected: []const lint.Rule) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const problems = try L.lint(arena.allocator(), src, .{});
    try std.testing.expectEqual(expected.len, problems.len);
    for (problems, expected) |p, r| try std.testing.expectEqual(r, p.rule);
}

test "lint: clean code says nothing" {
    try expectProblems(
        \\let n = 3
        \\let e: { name: string } = { name: a }
        \\let S = shape [int]
        \\def double [x: int, _y] -> int { $x * 2 }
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
        \\echo $args $in
        \\
    , &.{});
}

test "lint: a text that does not parse gets the parser's refusals and nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const problems = try L.lint(arena.allocator(), "echo $nope\nlet x = (1 + \n", .{});
    try std.testing.expectEqual(@as(usize, 1), problems.len);
    try std.testing.expectEqual(lint.Rule.syntax, problems[0].rule);
    // What the parser refuses is not said again: a record key twice, a
    // non-exhaustive match without a shape, a parameter twice, a `def`
    // of the language's own word, a comparison chained, `$x` bare in a
    // string, an operator without its spaces.
    for ([_][]const u8{
        "let r = { a: 1, a: 2 }",
        "match 1 { 1 => 2 }",
        "def twice [a, a] { $a }",
        "def if [x] { $x }",
        "1 < 2 < 3",
        "echo \"hi $x\"",
        "let a = 1\nlet b = $a -1",
    }) |src| {
        const ps = try L.lint(arena.allocator(), src, .{});
        try std.testing.expect(ps.len >= 1);
        for (ps) |p| try std.testing.expectEqual(lint.Rule.syntax, p.rule);
    }
}

test "lint: typed let, a literal value against a primitive shape" {
    try expectProblems(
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
        \\let u: int | string = 2.5
        \\echo $a $b $c $d $ok1 $ok2 $ok3 $t $n $li $byname $bycmd $sh $u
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

test "lint: unbound and used-before-let" {
    try expectProblems(
        \\echo $nope
        \\echo $x
        \\let x = 1
        \\def f { echo $later }
        \\let later = 2
        \\echo "hi ${who}"
        \\let self = $self
        \\
    , &.{
        "1:6: $nope is not bound anywhere in scope",
        "2:6: $x is used before `let x`",
        "6:10: $who is not bound anywhere in scope",
        "7:12: $self is used before `let self`",
    });
}

test "lint: what binds a name, and where it is seen (negatives)" {
    // Shadowing, closures, `for`, patterns of every kind, `${...}` with a
    // field, `-$x`, the implicit names, the script's `$args`, a `let` in
    // a block of the same frame, a rebinding, a recursive `def`, a shape
    // named by `$S`.
    try expectProblems(
        \\let x = 1
        \\def f [x] { $x + 1 }
        \\def outer [n] { let add = fn [m] { $m + $n }; $add 1 }
        \\for item in [1, 2] { echo $item }
        \\echo $item
        \\match [1, 2, 3] { [$first, ..$rest] => echo $first $rest; _ => 0 }
        \\match { a: 1, b: 2 } { { a: $one, b } => echo $one $b; _ => 0 }
        \\match (stat x) { ok { size } => echo $size; ok _ => 0; err $why => echo $why }
        \\let rec = { name: n }
        \\echo "${rec.name} and ${x}" -$x
        \\[1] | map { $it + 1 } | reduce 0 { $acc + $it }
        \\echo $in $args
        \\if true { let inner = 1 }
        \\echo $inner
        \\let x = $x + 1
        \\def down [k] { if $k > 0 { down ($k - 1) } else { 0 } }
        \\let S = shape int
        \\def typed [v: $S] { $v }
        \\let r = if true { let r = 1; $r } else { 2 }
        \\echo $r
        \\
    , &.{});
}

test "lint: unused let and parameter inside a function, not at the top" {
    try expectProblems(
        \\let exported = 1
        \\def f [a, b, _c] {
        \\  let unused = $a
        \\  let used = $a
        \\  let _spare = 1
        \\  echo $used
        \\}
        \\[1] | map { let t = 2; $it }
        \\def g [h] { h 1 }
        \\def k [] { let step = fn [n] { $n }; step 1 }
        \\
    , &.{
        "2:11: parameter b is never used (a name that starts with `_` is meant unused)",
        "3:7: let unused is never used",
        "8:17: let t is never used",
    });
}

test "lint: match, dead arms and what a shape leaves uncovered" {
    try expectProblems(
        \\let r = 1
        \\match $r { _ => echo any; 1 => echo one }
        \\match $r { 1 => a; 1 => b; _ => c }
        \\match $r { ok _ => a; ok 5 => b; err _ => c }
        \\match $r { $x => a; $y => b }
        \\match dir: dir | file | symlink { dir => 1; file => 2 }
        \\match $r: bool { true => 1 }
        \\match $r: result { ok _ => 1 }
        \\
    , &.{
        "2:27: unreachable arm: a catch-all arm comes before it",
        "3:20: unreachable arm: an arm before it matches everything this one does",
        "4:23: unreachable arm: an arm before it matches everything this one does",
        "5:21: unreachable arm: a catch-all arm comes before it",
        "6:1: match: the arms do not cover symlink",
        "7:1: match: the arms do not cover false",
        "8:1: match: the arms do not cover err any",
    });
    // Covered, guarded, or not decidable here (a `$shape`).
    try expectProblems(
        \\let r = 1
        \\let T = shape (a | b)
        \\match $r { 1 if $r > 0 => a; 1 => b; _ => c }
        \\match $r: dir | file { dir => 1; file => 2 }
        \\match $r: bool { true => 1; false => 0 }
        \\match $r: $T { a => 1 }
        \\match $r: { kind: a | b } { { kind: a } => 1; { kind: b } => 2 }
        \\match $r { 1 => a; 2 => b; _ => c }
        \\match $r { ok 5 => a; ok _ => b; err _ => c }
        \\
    , &.{});
}

test "lint: duplicate keys in a record pattern and a record shape" {
    try expectProblems(
        \\let v = { a: 1 }
        \\match $v { { a: 1, a: 2 } => 1; _ => 0 }
        \\let s: { a: int, a: string } = $v
        \\match $v { { a: 1, b: 2 } => 1; _ => 0 }
        \\
    , &.{
        "2:20: pattern: `a` given twice",
        "3:18: shape: `a:` given twice",
    });
}

test "lint: def shadowing a builtin" {
    try expectProblems(
        \\def map [x] { $x }
        \\
    , &.{"1:5: def map shadows the builtin `map`"});
}

test "lint: a map that does something, feeding a stage that stops early" {
    try expectProblems(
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
    try expectProblems(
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

const FakeModules = struct {
    fn load(_: ?*anyopaque, _: std.mem.Allocator, from: []const u8, module: []const u8) ?[]const u8 {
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

test "lint: a map that does something through a module's function" {
    const opts: lint.Options = .{ .path = "test.msh", .modules = .{ .load = FakeModules.load } };
    try expectProblemsWith(
        \\let m = (use scripts/files.msh)
        \\let files = (ls data)
        \\$files | map { $m.tidy $it } | first 5
        \\$files | map { $m.careful $it } | find { $it == 1 }
        \\$files | map { $m.log $it } | any { true }
        \\let lib = (use files)
        \\$files | map { $lib.tidy $it } | first
        \\let tidy = $m.tidy
        \\let wipe = fn [f] { write $f.name "" }
        \\$files | map { $tidy $it } | first 2
        \\$files | map { $wipe $it } | any { true }
        \\
    , opts, &.{
        "3:10: `map` runs its block only for the items `first` asks for, and this block does something (`$m.tidy`): use `each` to do it for every item, or put `eager` before `first`",
        "4:10: `map` runs its block only for the items `find` asks for, and this block does something (`$m.careful`): use `each` to do it for every item, or put `eager` before `find`",
        "5:10: `map` runs its block only for the items `any` asks for, and this block does something (`$m.log`): use `each` to do it for every item, or put `eager` before `any`",
        "7:10: `map` runs its block only for the items `first` asks for, and this block does something (`$lib.tidy`): use `each` to do it for every item, or put `eager` before `first`",
        "10:10: `map` runs its block only for the items `first` asks for, and this block does something (`$tidy`): use `each` to do it for every item, or put `eager` before `first`",
        "11:10: `map` runs its block only for the items `any` asks for, and this block does something (`$wipe`): use `each` to do it for every item, or put `eager` before `any`",
    });
    // A function that does nothing, one the module does not have, a
    // module that is not found, a name that is no module, no reader.
    try expectProblemsWith(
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
    , opts, &.{});
    try expectProblems(
        \\let m = (use scripts/files.msh)
        \\ls | map { $m.tidy $it } | first 5
        \\
    , &.{});
}

test "lint: a call that cannot be right: the file's own functions and the language's verbs" {
    try expectProblems(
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
        \\for x in [1] { break }
        \\def early [x] { return $x }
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
        "12:16: msh has no `break`: a loop runs to its end; `take-while`, `find` and `first` stop a pipeline early",
        "13:17: msh has no `return`: a function answers its last value, and `?` leaves early with an err",
    });
    // Right, or not for the lint to say: a name bound some other way, a
    // `def` given twice, a host's command, the verbs used as they may be.
    try expectProblems(
        \\def add [a, b] { $a + $b }
        \\def return [x] { $x }
        \\let f = fn [x] { $x }
        \\def twice [a] { $a }
        \\def twice [a, b] { $a + $b }
        \\add 1 2
        \\return 5
        \\f 1 2 3
        \\twice 1 2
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
        \\def inner [] { def add [x] { $x }; add 1 }
        \\
    , &.{});
}

test "lint: a range with no end, asked for whole" {
    try expectProblems(
        \\range 0
        \\let all = (range 0 | map { $it * 2 })
        \\range 0 | filter { $it > 3 } | len
        \\range 0 | sort | first 3
        \\def count-up [] { range 0 | len }
        \\def boxed [] { (range 0) }
        \\
    , &.{
        "1:1: `range` with no end is asked for whole here, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find`",
        "2:12: `range` with no end is asked for whole here, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find`",
        "3:1: `range` with no end is asked for whole here, by `len`, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find` before `len`",
        "4:1: `range` with no end is asked for whole here, by `sort`, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find` before `sort`",
        "5:19: `range` with no end is asked for whole here, by `len`, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find` before `len`",
        "6:17: `range` with no end is asked for whole here, which never finishes: give it an end, or take some of it with `first`, `take-while` or `find`",
    });
    try expectProblems(
        \\range 0 5
        \\range 0 | map { $it * 2 } | first 3
        \\range 0 | take-while { $it < 5 } | len
        \\range 0 | chunk 4 | uniq | find { true }
        \\def evens [] { range 0 | filter { $it % 2 == 0 } }
        \\def pick [n] { if $n > 0 { range 0 | map { $it + $n } } else { range 0 } }
        \\for i in (range 0) { echo $i }
        \\for i in (range 0 | map { $it * 2 }) { echo $i }
        \\range 0 | my-stage
        \\def which [v] { match $v { 1 => range 0; _ => range 1 } }
        \\
    , &.{});
}

test "lint: a block that does something, in any stage that runs one, and through a name" {
    try expectProblems(
        \\let files = (ls data)
        \\$files | filter { rm $it.name; true } | first
        \\$files | skip-while { note $it.name; false } | find { true }
        \\
    , &.{
        "2:10: `filter` runs its block only for the items `first` asks for, and this block does something (`rm`): use `each` to do it for every item, or put `eager` before `first`",
        "3:10: `skip-while` runs its block only for the items `find` asks for, and this block does something (`note`): use `each` to do it for every item, or put `eager` before `find`",
    });
}

test "lint: each problem names its rule and how bad it is" {
    try expectRules("echo $nope\n", &.{.unbound});
    try expectRules("def f [] { let x = 1 }\n", &.{.unused});
    try expectRules("def map [x] { $x }\n", &.{.@"shadows-builtin"});
    try expectRules("[1] | first 1 2\n", &.{.arity});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ps = try L.lint(arena.allocator(), "def f [] { let x = $y }\n", .{});
    try std.testing.expectEqual(@as(usize, 2), ps.len);
    try std.testing.expectEqual(lint.Severity.err, ps[1].severity); // $y
    try std.testing.expectEqual(lint.Severity.warn, ps[0].severity); // x unused
    try std.testing.expectEqualStrings("unbound", ps[1].rule.name());
}

test "lint: at most as many problems as asked for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var src: std.ArrayList(u8) = .empty;
    for (0..200) |_| try src.appendSlice(arena.allocator(), "echo $nope\n");
    const ps = try L.lint(arena.allocator(), src.items, .{});
    try std.testing.expectEqual(@as(usize, lint.max_problems), ps.len);
}

test "lint: a chain that nests past the walk's bound stops it with a warning, not the stack" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "let x = 1");
    for (0..20000) |_| try src.appendSlice(a, " + 1");
    try src.appendSlice(a, "\necho $x$x.a");
    for (0..20000) |_| try src.appendSlice(a, ".b");
    try src.appendSlice(a, "\n");
    lint.low_frame = std.math.maxInt(usize);
    const top = @frameAddress();
    const ps = try L.lint(a, src.items, .{});
    var deep = false;
    for (ps) |p| deep = deep or p.rule == .@"too-deep";
    try std.testing.expect(deep);
    // What the walk's bound costs: the checker's domain asks for 1 MiB,
    // and the parse (which is over by then) for most of it in Debug.
    const used = top - lint.low_frame;
    std.debug.print("\nlint: the walk's {d} levels took {d} KB of stack\n", .{ lint.max_walk, used >> 10 });
    try std.testing.expect(used < 768 << 10);
}

test "lint: a 5,000-line text is linted in the checker's memory, quickly" {
    const gpa = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    var i: usize = 0;
    while (std.mem.count(u8, src.items, "\n") < 5000) : (i += 1) {
        try src.print(gpa,
            \\def f{d} [x, y] {{
            \\  let t = $x + $y
            \\  ls | where size > {d}kb | map {{ $it.name }} | first 3
            \\  match $t {{ 0 => "none"; _ => "some" }}
            \\}}
            \\let v{d} = (f{d} 1 2)
            \\echo "${{v{d}}}" $v{d}
            \\for n in [1, 2, 3] {{ echo $n }}
            \\
        , .{ i, i, i, i, i, i });
    }
    // The checker's region (user/mshcheck.zig).
    const buf = try gpa.alloc(u8, 12 << 20);
    defer gpa.free(buf);
    var fba = std.heap.FixedBufferAllocator.init(buf);
    const t0 = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    const ps = try L.lint(fba.allocator(), src.items, .{});
    const ns: u64 = @intCast(t0.durationTo(std.Io.Clock.Timestamp.now(std.testing.io, .awake)).raw.toNanoseconds());
    std.debug.print("\nlint: {d} bytes, {d} lines: {d} problems, {d} us, {d} bytes of arena\n", .{ src.items.len, std.mem.count(u8, src.items, "\n"), ps.len, ns / 1000, fba.end_index });
    try std.testing.expectEqual(@as(usize, 0), ps.len);
    try std.testing.expect(fba.end_index < 10 << 20);
}

test "lint: the analysis resolves references, nests scopes and lists what is visible" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\let x = 1
        \\def double [n] { $n * $x }
        \\double 4
        \\
    ;
    const an = try L.analyze(a, src, .{});
    try std.testing.expect(an.parsed);
    try std.testing.expectEqual(@as(usize, 2), an.scopes.len);
    const use_x = std.mem.lastIndexOf(u8, src, "$x").?;
    const bx = an.refAt(@intCast(use_x)).?;
    try std.testing.expectEqualStrings("x", bx.name);
    try std.testing.expectEqual(@as(u32, 4), bx.name_start); // `let x`
    try std.testing.expectEqual(@as(u32, 0), bx.at);
    try std.testing.expectEqual(@as(u32, 9), bx.stmt_end);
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

/// Every .msh under a folder, linted as the host tool does (unit files
/// too: they are msh records, and the unit table's own checks are
/// shared/units.zig's, tested there).
fn lintTree(io: std.Io, gpa: std.mem.Allocator, root: []const u8, count: *usize, wrong: *usize) !void {
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return error.SkipZigTest;
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".msh")) continue;
        const src = try entry.dir.readFileAlloc(io, entry.basename, gpa, .limited(4 << 20));
        defer gpa.free(src);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const ps = try L.lint(arena.allocator(), src, .{ .path = entry.path, .max = std.math.maxInt(usize) });
        count.* += 1;
        for (ps) |p| {
            const lc = lineCol(src, p.start);
            std.debug.print("{s}/{s}:{d}:{d}: {s} [{s}]\n", .{ root, entry.path, lc.line, lc.col, p.msg, p.rule.name() });
            wrong.* += 1;
        }
    }
}

test "lint: every .msh under boot/ and lib/msh/ lints clean" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var count: usize = 0;
    var wrong: usize = 0;
    try lintTree(io, gpa, "boot", &count, &wrong);
    try lintTree(io, gpa, "lib/msh", &count, &wrong);
    try std.testing.expect(count > 50);
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

/// What a page shows in order to say the lint finds it.
const shown_on_purpose = [_]struct { page: []const u8, line: []const u8, rule: lint.Rule }{
    // "An arm after one that fits anything can never be reached, and the
    // linter says so."
    .{ .page = "msh-control.md", .line = "match 3 { _ => \"anything\"; 3 => \"three\" }", .rule = .@"unreachable-arm" },
};

test "lint: the documentation's transcripts lint clean, a page as one session" {
    // The transcripts mshl's own test runs ("the documentation's examples
    // say what the language does"): each page's typed lines, in order,
    // as one script; a line whose answer is an error is left out (it is
    // there to show the error).
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pages: usize = 0;
    var wrong: usize = 0;
    for ([_][]const u8{ "docs", "docs/commands" }) |folder| {
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return error.SkipZigTest;
        defer dir.close(io);
        var walk = dir.iterate();
        while (try walk.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
            const page = try dir.readFileAlloc(io, entry.name, gpa, .limited(4 << 20));
            defer gpa.free(page);
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var script: std.ArrayList(u8) = .empty;
            var lines = std.mem.splitScalar(u8, page, '\n');
            var in_block = false;
            var typed: ?[]const u8 = null;
            var failed = false;
            while (true) {
                const next = lines.next();
                const line = next orelse "```";
                const fence = std.mem.startsWith(u8, line, "```");
                const starts = in_block and std.mem.startsWith(u8, line, "> ");
                if (typed != null and (starts or fence)) {
                    if (!failed) {
                        try script.appendSlice(a, typed.?);
                        try script.append(a, '\n');
                    }
                    typed = null;
                }
                if (fence) {
                    in_block = !in_block and std.mem.eql(u8, std.mem.trim(u8, line, " "), "```msh") and next != null;
                } else if (starts) {
                    typed = line[2..];
                    failed = false;
                } else if (typed != null and std.mem.startsWith(u8, line, "error: ")) {
                    failed = true;
                }
                if (next == null) break;
            }
            if (script.items.len == 0) continue;
            pages += 1;
            const ps = try L.lint(a, script.items, .{ .max = std.math.maxInt(usize) });
            problems: for (ps) |p| {
                const lc = lineCol(script.items, p.start);
                const at = std.mem.lastIndexOfScalar(u8, script.items[0..@min(p.start, script.items.len)], '\n');
                const from = if (at) |x| x + 1 else 0;
                const to = std.mem.indexOfScalarPos(u8, script.items, from, '\n') orelse script.items.len;
                for (shown_on_purpose) |s| {
                    if (std.mem.eql(u8, s.page, entry.name) and std.mem.eql(u8, s.line, script.items[from..to]) and s.rule == p.rule) continue :problems;
                }
                std.debug.print("{s}/{s}: `{s}` (line {d}): {s} [{s}]\n", .{ folder, entry.name, script.items[from..to], lc.line, p.msg, p.rule.name() });
                wrong += 1;
            }
        }
    }
    try std.testing.expect(pages > 3);
    try std.testing.expectEqual(@as(usize, 0), wrong);
}
