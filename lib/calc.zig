//! calc: arithmetic that is right.
//!
//! A calculator that keeps a number as a binary fraction of fixed size
//! answers `0.1 + 0.2` with `0.30000000000000004`, `1/3*3` with
//! `0.9999999999999999`, and `1e20 + 1 - 1e20` with `0`. This one keeps
//! every value as an exact fraction of two whole numbers of any size.
//! Addition, subtraction, multiplication, division and whole powers of
//! fractions are fractions, so nothing is ever rounded while a sum is
//! worked out, and the answer is the true one.
//!
//! Rounding happens in one place, when the answer is written in
//! decimal, and there it is not rounding either: digits are produced by
//! long division and every digit written is a digit of the true value.
//! An answer that ends is written whole (`0.3`). One that repeats is
//! written with its repeating part marked (`0.(3)`, `0.1(6)`), which is
//! also the whole of it. One too long for the room is cut, and says so
//! with `…`: it is never rounded up into a digit the value does not
//! have.
//!
//! What it does not do, and why it is left out and not approximated:
//! roots, logarithms, trigonometry and powers that are not whole
//! numbers. Their answers are not fractions, and a calculator that
//! computes them to some digits and then goes on calculating with those
//! digits is the calculator this is written not to be (`√2 × √2`
//! showing `1.9999999999999998`). Doing them properly is a number that
//! can be asked for more digits on demand, which is a larger piece of
//! work than this file.
//!
//! No floating point is used anywhere in here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Int = std.math.big.int.Managed;

pub const Error = error{
    /// The text is not an expression. `Parser.at` is where it stopped.
    Syntax,
    DivideByZero,
    /// A power that is not a whole number (`2^0.5`): not a fraction.
    NotWhole,
    /// The answer, or a step on the way to it, is too large to hold:
    /// more than `max_bits` bits (`9^9^9`).
    TooLarge,
    OutOfMemory,
};

/// The size a value may reach: 400,000 bits is about 120,000 decimal
/// digits. A power is checked against it before it is worked out.
pub const max_bits = 400_000;

/// An exact fraction: `n / d`, `d` at least 1, in lowest terms.
pub const Num = struct {
    n: Int,
    d: Int,

    pub fn fromInt(a: Allocator, v: i64) Error!Num {
        return .{ .n = try Int.initSet(a, v), .d = try Int.initSet(a, 1) };
    }

    pub fn isZero(x: Num) bool {
        return x.n.eqlZero();
    }

    pub fn isWhole(x: Num) bool {
        return x.d.toConst().orderAgainstScalar(1) == .eq;
    }

    pub fn negative(x: Num) bool {
        return !x.n.isPositive() and !x.n.eqlZero();
    }

    pub fn eql(x: Num, y: Num) bool {
        return x.n.order(y.n) == .eq and x.d.order(y.d) == .eq;
    }
};

fn tooLarge(x: *const Int) bool {
    return x.bitCountAbs() > max_bits;
}

/// `n / d` in lowest terms with a positive `d`. Takes both.
fn reduced(a: Allocator, n_in: Int, d_in: Int) Error!Num {
    var n = n_in;
    var d = d_in;
    if (d.eqlZero()) return Error.DivideByZero;
    if (!d.isPositive()) {
        n.negate();
        d.negate();
    }
    if (n.eqlZero()) {
        try d.set(1);
        return .{ .n = n, .d = d };
    }
    var g = try Int.init(a);
    try g.gcd(&n, &d);
    if (g.toConst().orderAgainstScalar(1) != .eq) {
        var q = try Int.init(a);
        var r = try Int.init(a);
        try q.divTrunc(&r, &n, &g);
        n = q;
        var q2 = try Int.init(a);
        try q2.divTrunc(&r, &d, &g);
        d = q2;
    }
    if (tooLarge(&n) or tooLarge(&d)) return Error.TooLarge;
    return .{ .n = n, .d = d };
}

pub fn add(a: Allocator, x: Num, y: Num) Error!Num {
    var l = try Int.init(a);
    try l.mul(&x.n, &y.d);
    var r = try Int.init(a);
    try r.mul(&y.n, &x.d);
    var n = try Int.init(a);
    try n.add(&l, &r);
    var d = try Int.init(a);
    try d.mul(&x.d, &y.d);
    return reduced(a, n, d);
}

pub fn neg(a: Allocator, x: Num) Error!Num {
    var n = try x.n.cloneWithDifferentAllocator(a);
    n.negate();
    return .{ .n = n, .d = x.d };
}

pub fn sub(a: Allocator, x: Num, y: Num) Error!Num {
    return add(a, x, try neg(a, y));
}

pub fn mul(a: Allocator, x: Num, y: Num) Error!Num {
    var n = try Int.init(a);
    try n.mul(&x.n, &y.n);
    var d = try Int.init(a);
    try d.mul(&x.d, &y.d);
    return reduced(a, n, d);
}

pub fn div(a: Allocator, x: Num, y: Num) Error!Num {
    if (y.isZero()) return Error.DivideByZero;
    var n = try Int.init(a);
    try n.mul(&x.n, &y.d);
    var d = try Int.init(a);
    try d.mul(&x.d, &y.n);
    return reduced(a, n, d);
}

/// `x` to the power `y`, where `y` is a whole number of either sign.
pub fn pow(a: Allocator, x: Num, y: Num) Error!Num {
    if (!y.isWhole()) return Error.NotWhole;
    const e_abs: u32 = y.n.toConst().abs().toInt(u32) catch return Error.TooLarge;
    const inverse = y.negative();
    if (x.isZero()) {
        if (inverse) return Error.DivideByZero;
        // 0^0 is 1, as every calculator and the empty product have it.
        return Num.fromInt(a, if (e_abs == 0) 1 else 0);
    }
    // The answer's size, before it is worked out.
    const bits = @max(x.n.bitCountAbs(), x.d.bitCountAbs());
    if (bits > 1 and @as(u64, bits) * e_abs > max_bits) return Error.TooLarge;
    var n = try Int.init(a);
    try n.pow(&x.n, e_abs);
    var d = try Int.init(a);
    try d.pow(&x.d, e_abs);
    // A power of a fraction in lowest terms is in lowest terms.
    if (inverse) return reduced(a, d, n);
    return .{ .n = n, .d = d };
}

// ---------------------------------------------------------------- parse
//
//   sum     = product (('+' | '-') product)*
//   product = signed (('*' | '/') signed)*
//   signed  = ('-' | '+') signed | power
//   power   = percent ('^' signed)?          2^3^2 is 2^(3^2); -2^2 is -(2^2)
//   percent = atom '%'*                       50% is 1/2
//   atom    = number | '(' sum ')'
//   number  = digits ['.' digits] | '.' digits, then ['e' ['+'|'-'] digits]
//
// `×`, `·` and `x` are `*`; `÷` and `:` are `/`; `−` is `-`. Spaces and
// `_` between digits are passed over. A comma is refused: it is a
// decimal mark to half the world and a separator to the other half.

pub const Parser = struct {
    a: Allocator,
    src: []const u8,
    /// Where the parser is; after `Error.Syntax`, where it could not go on.
    at: usize = 0,
    depth: usize = 0,

    const max_depth = 200;

    fn skip(p: *Parser) void {
        while (p.at < p.src.len and (p.src[p.at] == ' ' or p.src[p.at] == '\t')) p.at += 1;
    }

    /// One of `forms` next, passed over.
    fn take(p: *Parser, forms: []const []const u8) bool {
        p.skip();
        for (forms) |f| {
            if (std.mem.startsWith(u8, p.src[p.at..], f)) {
                p.at += f.len;
                return true;
            }
        }
        return false;
    }

    fn sum(p: *Parser) Error!Num {
        var v = try p.product();
        while (true) {
            if (p.take(&.{"+"})) {
                v = try add(p.a, v, try p.product());
            } else if (p.take(&.{ "-", "\u{2212}" })) {
                v = try sub(p.a, v, try p.product());
            } else return v;
        }
    }

    fn product(p: *Parser) Error!Num {
        var v = try p.signed();
        while (true) {
            if (p.take(&.{ "*", "\u{00d7}", "\u{00b7}", "x" })) {
                v = try mul(p.a, v, try p.signed());
            } else if (p.take(&.{ "/", "\u{00f7}", ":" })) {
                v = try div(p.a, v, try p.signed());
            } else return v;
        }
    }

    fn signed(p: *Parser) Error!Num {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > max_depth) return Error.TooLarge;
        if (p.take(&.{ "-", "\u{2212}" })) return neg(p.a, try p.signed());
        if (p.take(&.{"+"})) return p.signed();
        return p.power();
    }

    fn power(p: *Parser) Error!Num {
        const base = try p.percent();
        if (p.take(&.{"^"})) return pow(p.a, base, try p.signed());
        return base;
    }

    fn percent(p: *Parser) Error!Num {
        var v = try p.atom();
        while (p.take(&.{"%"})) v = try div(p.a, v, try Num.fromInt(p.a, 100));
        return v;
    }

    fn atom(p: *Parser) Error!Num {
        p.skip();
        if (p.take(&.{"("})) {
            p.depth += 1;
            defer p.depth -= 1;
            if (p.depth > max_depth) return Error.TooLarge;
            const v = try p.sum();
            if (!p.take(&.{")"})) return Error.Syntax;
            return v;
        }
        return p.number();
    }

    fn number(p: *Parser) Error!Num {
        var digits: std.ArrayList(u8) = .empty;
        var frac: usize = 0;
        var seen_point = false;
        var any = false;
        while (p.at < p.src.len) : (p.at += 1) {
            const c = p.src[p.at];
            if (c >= '0' and c <= '9') {
                try digits.append(p.a, c);
                if (seen_point) frac += 1;
                any = true;
            } else if (c == '.' and !seen_point) {
                seen_point = true;
            } else if (c == '_' and any) {
                continue;
            } else break;
        }
        if (!any) return Error.Syntax;
        // An exponent, if what follows `e` is one. (`2e` is not.)
        var exp: i64 = 0;
        if (p.at < p.src.len and (p.src[p.at] == 'e' or p.src[p.at] == 'E')) {
            var q = p.at + 1;
            var minus = false;
            if (q < p.src.len and (p.src[q] == '+' or p.src[q] == '-')) {
                minus = p.src[q] == '-';
                q += 1;
            }
            const first = q;
            while (q < p.src.len and p.src[q] >= '0' and p.src[q] <= '9') : (q += 1) {
                exp = exp * 10 + (p.src[q] - '0');
                if (exp > max_bits) return Error.TooLarge;
            }
            if (q == first) return Error.Syntax;
            if (minus) exp = -exp;
            p.at = q;
        }
        var n = try Int.init(p.a);
        n.setString(10, digits.items) catch return Error.Syntax;
        // digits / 10^frac * 10^exp
        const shift: i64 = exp - @as(i64, @intCast(frac));
        const ten = try Int.initSet(p.a, 10);
        var scale = try Int.init(p.a);
        const by: u32 = @intCast(@abs(shift));
        if (@as(u64, by) * 4 > max_bits) return Error.TooLarge;
        try scale.pow(&ten, by);
        if (shift >= 0) {
            var whole = try Int.init(p.a);
            try whole.mul(&n, &scale);
            return reduced(p.a, whole, try Int.initSet(p.a, 1));
        }
        return reduced(p.a, n, scale);
    }
};

/// The value of an expression. On `Error.Syntax`, `at.*` is the byte
/// where it stopped making sense.
pub fn eval(a: Allocator, src: []const u8, at: ?*usize) Error!Num {
    var p: Parser = .{ .a = a, .src = src };
    errdefer if (at) |x| {
        x.* = p.at;
    };
    const v = try p.sum();
    p.skip();
    if (p.at != p.src.len) return Error.Syntax;
    return v;
}

// --------------------------------------------------------------- write

pub const Written = struct {
    /// The value in decimal. Every digit in it is a digit of the value.
    text: []const u8,
    /// Whether `text` is the whole value: it ended, or its repeating
    /// part is marked. False when it was cut (`…`).
    whole: bool,
    /// `n/d` when the value is not a whole number and both are short
    /// enough to be worth reading; else empty.
    fraction: []const u8,
};

/// The value written in decimal, to at most `figures` significant
/// digits (at least 4).
/// A whole number in decimal.
fn dec(a: Allocator, v: Int) Error![]const u8 {
    return v.toString(a, 10, .lower) catch |err| switch (err) {
        error.OutOfMemory => Error.OutOfMemory,
        else => unreachable, // base 10 is a base
    };
}

pub fn write(a: Allocator, x: Num, figures_in: usize) Error!Written {
    const figures = @max(figures_in, 4);
    var out: std.ArrayList(u8) = .empty;
    if (x.isZero()) return .{ .text = "0", .whole = true, .fraction = "" };
    if (x.negative()) try out.appendSlice(a, "-");
    var n = try x.n.cloneWithDifferentAllocator(a);
    n.abs();
    var d = try x.d.cloneWithDifferentAllocator(a);

    // E: the place of the first significant digit (value = m * 10^E
    // with 1 <= m < 10). From the lengths, then put right by comparing.
    const nd = (try dec(a, n)).len;
    const dd = (try dec(a, d)).len;
    var e: i64 = @as(i64, @intCast(nd)) - @as(i64, @intCast(dd));
    var ten = try Int.initSet(a, 10);
    // Scale so the first digit comes out of one division: n / (d * 10^E).
    var sn = try n.cloneWithDifferentAllocator(a);
    var sd = try d.cloneWithDifferentAllocator(a);
    {
        var scale = try Int.init(a);
        try scale.pow(&ten, @intCast(@abs(e)));
        var t = try Int.init(a);
        if (e >= 0) {
            try t.mul(&sd, &scale);
            sd = t;
        } else {
            try t.mul(&sn, &scale);
            sn = t;
        }
    }
    if (sn.order(sd) == .lt) {
        // The estimate was one too high: m < 1.
        e -= 1;
        var t = try Int.init(a);
        try t.mul(&sn, &ten);
        sn = t;
    }

    // Long division: `figures` digits, or fewer if it ends. A remainder
    // seen before means the digits since then repeat for ever; that is
    // looked for when the remainders are small enough to keep.
    var digits: std.ArrayList(u8) = .empty;
    var q = try Int.init(a);
    var r = try Int.init(a);
    var rem = sn;
    var seen: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    const track = sd.toConst().fits(u64) and sd.toConst().bitCountAbs() <= 60;
    var cycle: ?struct { start: usize, len: usize } = null;
    var ended = false;
    // A repeat is worth finding a little past what will be shown: the
    // mark needs the whole of the repeating part.
    const limit = figures + 1;
    while (digits.items.len < limit) {
        try q.divTrunc(&r, &rem, &sd);
        const digit = q.toConst().toInt(u8) catch return Error.TooLarge;
        try digits.append(a, '0' + digit);
        if (r.eqlZero()) {
            ended = true;
            break;
        }
        if (track) {
            const key = r.toConst().toInt(u64) catch unreachable;
            const gop = try seen.getOrPut(a, key);
            if (gop.found_existing) {
                // The digit after position `value_ptr` begins the part
                // that the digit after this one begins again.
                cycle = .{ .start = gop.value_ptr.* + 1, .len = digits.items.len - 1 - gop.value_ptr.* };
                break;
            }
            gop.value_ptr.* = digits.items.len - 1;
        }
        var t = try Int.init(a);
        try t.mul(&r, &ten);
        rem = t;
        r = try Int.init(a);
    }
    var cut = !ended and cycle == null;
    if (cut) digits.items.len = figures; // the look-ahead digit is not shown
    // The repeat as early as it can be said to begin: 0.(142857), not
    // 0.1(428571). If the digit before it is its own last, it begins
    // one sooner.
    if (cycle) |*c| {
        while (c.start > 0 and digits.items[c.start - 1] == digits.items[c.start + c.len - 1]) c.start -= 1;
    }

    // Lay it out. Plain where the point falls among the figures or a
    // few zeros before them; otherwise d.ddd e±E.
    const plain = e >= -9 and e < @as(i64, @intCast(figures));
    var whole = !cut;
    if (plain) {
        const int_len: usize = if (e >= 0) @intCast(e + 1) else 0;
        // A repeat is marked only if all of it is after the point; one
        // that begins before it begins again after it just as well.
        var mark: ?struct { start: usize, len: usize } = null;
        if (cycle) |c| {
            const start = @max(c.start, int_len);
            // Unrolled so that it starts after the point: the digits to
            // `start` must be there to write.
            while (digits.items.len < start + c.len) try digits.append(a, digits.items[digits.items.len - c.len]);
            if (start + c.len <= figures + 1) {
                mark = .{ .start = start, .len = c.len };
                digits.items.len = start + c.len;
            } else {
                // The repeating part is longer than the room: cut.
                digits.items.len = @min(digits.items.len, figures);
                while (digits.items.len < figures) try digits.append(a, digits.items[digits.items.len - c.len]);
                cut = true;
                whole = false;
            }
        }
        if (e < 0) {
            // The zeros after the point are not among the digits
            // worked out; a repeat that begins at the first of those
            // and ends in zeros begins among these: 0.(09), not
            // 0.0(90).
            var lead: usize = @intCast(-e - 1);
            if (mark) |m| if (m.start == 0) {
                while (lead > 0 and digits.items[m.len - 1] == '0') : (lead -= 1) std.mem.rotate(u8, digits.items[0..m.len], m.len - 1);
            };
            try out.appendSlice(a, "0.");
            try out.appendNTimes(a, '0', lead);
        }
        for (digits.items, 0..) |dg, i| {
            if (e >= 0 and i == int_len) try out.append(a, '.');
            if (mark) |m| if (i == m.start) try out.append(a, '(');
            try out.append(a, dg);
        }
        if (mark != null) try out.append(a, ')');
        // A whole number shorter than its place: 1200 from "12".
        if (e >= 0 and digits.items.len < int_len) try out.appendNTimes(a, '0', int_len - digits.items.len);
        if (cut) try out.appendSlice(a, "\u{2026}");
    } else {
        // A repeat is not marked here; it is cut like anything long.
        if (cycle != null) {
            while (digits.items.len < figures) try digits.append(a, digits.items[digits.items.len - cycle.?.len]);
            digits.items.len = figures;
            cut = true;
            whole = false;
        }
        try out.append(a, digits.items[0]);
        if (digits.items.len > 1) {
            try out.append(a, '.');
            try out.appendSlice(a, digits.items[1..]);
        }
        if (cut) try out.appendSlice(a, "\u{2026}");
        try out.print(a, "e{s}{d}", .{ if (e < 0) "-" else "+", @abs(e) });
    }

    var fraction: []const u8 = "";
    if (!x.isWhole() and nd + dd <= 40) {
        var f: std.ArrayList(u8) = .empty;
        if (x.negative()) try f.append(a, '-');
        try f.appendSlice(a, try dec(a, n));
        try f.append(a, '/');
        try f.appendSlice(a, try dec(a, d));
        fraction = f.items;
    }
    return .{ .text = out.items, .whole = whole, .fraction = fraction };
}

/// An expression's value, written. The one call a calculator makes.
pub fn calculate(a: Allocator, src: []const u8, figures: usize, at: ?*usize) Error!Written {
    return write(a, try eval(a, src, at), figures);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn expectCalc(src: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const w = try calculate(arena.allocator(), src, 20, null);
    try testing.expectEqualStrings(want, w.text);
}

test "calc: the sums a binary fraction gets wrong" {
    try expectCalc("0.1 + 0.2", "0.3");
    try expectCalc("0.1 + 0.2 - 0.3", "0");
    try expectCalc("1/3*3", "1");
    try expectCalc("1e20 + 1 - 1e20", "1");
    try expectCalc("1.1 * 1.1", "1.21");
    try expectCalc("4.35 * 100", "435");
    try expectCalc("0.7 + 0.1", "0.8");
    try expectCalc("3 * 1.1", "3.3");
    try expectCalc("9007199254740993 - 9007199254740992", "1");
    try expectCalc("(1/3 + 1/3 + 1/3) ^ 100", "1");
    try expectCalc("1/49*49", "1");
    try expectCalc("10^30 + 0.000000000001 - 10^30", "1e-12");
    try expectCalc("10^30 + 0.000001 - 10^30", "0.000001");
    try expectCalc("123456789012345678901234567890 * 987654321098765432109876543210 / 987654321098765432109876543210", "1.2345678901234567890…e+29");
}

test "calc: the order of things" {
    try expectCalc("2 + 3 * 4", "14");
    try expectCalc("(2 + 3) * 4", "20");
    try expectCalc("2 ^ 3 ^ 2", "512");
    try expectCalc("-2 ^ 2", "-4");
    try expectCalc("(-2) ^ 2", "4");
    try expectCalc("2 ^ -2", "0.25");
    try expectCalc("8 / 4 / 2", "1");
    try expectCalc("8 - 4 - 2", "2");
    try expectCalc("--3", "3");
    try expectCalc("50%", "0.5");
    try expectCalc("200 * 15%", "30");
    try expectCalc("6 \u{00f7} 4 \u{00d7} 2 \u{2212} 1", "2");
    try expectCalc(" .5 + 1_000 ", "1000.5");
    try expectCalc("1.5e3", "1500");
    try expectCalc("12e-1", "1.2");
    try expectCalc("0^0", "1");
}

test "calc: written whole, with its repeat marked, or cut and saying so" {
    try expectCalc("1/3", "0.(3)");
    try expectCalc("2/3", "0.(6)");
    try expectCalc("1/6", "0.1(6)");
    try expectCalc("1/7", "0.(142857)");
    try expectCalc("22/7", "3.(142857)");
    try expectCalc("100/3", "33.(3)");
    try expectCalc("1/11", "0.(09)");
    try expectCalc("-1/12", "-0.08(3)");
    try expectCalc("1/8", "0.125");
    try expectCalc("1/1024", "0.0009765625");
    // 1/97 repeats after 96 digits: more than the room. Cut, never
    // rounded: the 20th digit of 0.010309278350515463917... is 1.
    try expectCalc("1/97", "0.010309278350515463917…");
    // 2/3 cut is 0.666…6, not …67.
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const w = try calculate(arena.allocator(), "2/3 + 1/97", 8, null);
        try testing.expectEqualStrings("0.67697594…", w.text);
        try testing.expect(!w.whole);
        try testing.expectEqualStrings("197/291", w.fraction);
    }
    try expectCalc("10^25", "1e+25");
    try expectCalc("12345678901234567890123", "1.2345678901234567890…e+22");
    try expectCalc("1/10^12", "1e-12");
    try expectCalc("1/3/10^12", "3.3333333333333333333…e-13");
    try expectCalc("123456789 * 1000", "123456789000");
    try expectCalc("0", "0");
    try expectCalc("-0", "0");
}

test "calc: what is refused, and where" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var at: usize = 0;
    try testing.expectError(Error.DivideByZero, eval(a, "1/0", null));
    try testing.expectError(Error.DivideByZero, eval(a, "1/(2-2)", null));
    try testing.expectError(Error.DivideByZero, eval(a, "0^-1", null));
    try testing.expectError(Error.NotWhole, eval(a, "2^0.5", null));
    try testing.expectError(Error.TooLarge, eval(a, "9^9^9", null));
    try testing.expectError(Error.TooLarge, eval(a, "1e999999999", null));
    try testing.expectError(Error.Syntax, eval(a, "2 +", &at));
    try testing.expectEqual(@as(usize, 3), at);
    try testing.expectError(Error.Syntax, eval(a, "2 3", &at));
    try testing.expectEqual(@as(usize, 2), at);
    try testing.expectError(Error.Syntax, eval(a, "1,5", &at));
    try testing.expectEqual(@as(usize, 1), at);
    try testing.expectError(Error.Syntax, eval(a, "(1+2", null));
    try testing.expectError(Error.Syntax, eval(a, "", null));
    try testing.expectError(Error.Syntax, eval(a, "2e", null));
}

test "calc: every answer is the one Python's fractions give" {
    // tools/calc-fixture.py: expressions made at random and worked out
    // with Python's `fractions.Fraction`, an exact implementation that
    // shares nothing with this one. Each line is `expression<TAB>n/d`,
    // or `expression<TAB>!` for a division by zero.
    const fixture = @embedFile("testdata/calc-fixture.txt");
    var lines = std.mem.tokenizeScalar(u8, fixture, '\n');
    var checked: usize = 0;
    while (lines.next()) |line| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const src = line[0..tab];
        const want = line[tab + 1 ..];
        if (std.mem.eql(u8, want, "!")) {
            try testing.expectError(Error.DivideByZero, eval(a, src, null));
        } else {
            const v = eval(a, src, null) catch |err| {
                std.debug.print("calc: {s} failed with {t}\n", .{ src, err });
                return err;
            };
            const got = try std.fmt.allocPrint(a, "{s}/{s}", .{ try v.n.toString(a, 10, .lower), try v.d.toString(a, 10, .lower) });
            if (!std.mem.eql(u8, got, want)) {
                std.debug.print("calc: {s} is {s}, not {s}\n", .{ src, want, got });
                return error.WrongAnswer;
            }
            // And what is written is the value: read back, when it is
            // the whole of it and has no mark in it, it is the same.
            const w = try write(a, v, 60);
            if (w.whole and std.mem.indexOfScalar(u8, w.text, '(') == null) {
                const back = try eval(a, w.text, null);
                if (!back.eql(v)) {
                    std.debug.print("calc: {s} was written {s}, which is another number\n", .{ src, w.text });
                    return error.WrittenWrong;
                }
            }
        }
        checked += 1;
    }
    try testing.expect(checked >= 2000);
}

test "calc: a cut answer's digits are the value's, to the last one" {
    // Against digits worked out another way: floor(v * 10^k) as one
    // big division, for values with long expansions.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][]const u8{ "1/97", "355/113", "1/998001", "2^200/3^120", "17/23e40", "1/3e-30", "123456789/987654321" };
    for (cases) |src| {
        const v = try eval(a, src, null);
        const w = try write(a, v, 50);
        // Strip to the digits.
        var digits: std.ArrayList(u8) = .empty;
        for (w.text) |c| {
            if (c == 'e') break;
            if (c >= '0' and c <= '9') try digits.append(a, c);
        }
        const shown = std.mem.trimStart(u8, digits.items, "0");
        // The same many digits by one division: n * 10^k / d, with k
        // chosen so that the quotient has at least that many.
        var ten = try Int.initSet(a, 10);
        var scale = try Int.init(a);
        try scale.pow(&ten, 400);
        var big = try Int.init(a);
        try big.mul(&v.n, &scale);
        var q = try Int.init(a);
        var r = try Int.init(a);
        try q.divTrunc(&r, &big, &v.d);
        q.abs();
        const truth = try q.toString(a, 10, .lower);
        try testing.expect(shown.len >= 20);
        try testing.expectEqualStrings(truth[0..shown.len], shown);
    }
}
