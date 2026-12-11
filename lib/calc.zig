//! calc: arithmetic that is right.
//!
//! A calculator that keeps a number as a binary fraction of fixed size
//! answers `0.1 + 0.2` with `0.30000000000000004`, `1/3*3` with
//! `0.9999999999999999`, and `1e20 + 1 - 1e20` with `0`. This one keeps
//! every value as an exact fraction of two whole numbers of any size.
//! Addition, subtraction, multiplication, division and whole powers of
//! fractions are fractions, so nothing is ever rounded while a sum is
//! worked out, and the answer is the true one. (A whole power whose
//! exact value would be larger than `max_bits`, `2^(10^7)`, is the one
//! fraction kept as the expression that makes it and written from an
//! interval, as an irrational value is below.)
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
//! Roots, powers that are not whole, `e`, logarithms and trigonometry
//! have answers that are not fractions. They are not worked out to
//! some digits and then calculated on with those digits: that is how a
//! calculator comes to say `√2 × √2 = 1.9999999999999998`. A value
//! here is a fraction times one of a few kinds of number this file
//! knows exactly (`π`, `√n`, `e^r`, `ln r`), and arithmetic on those
//! is done exactly where it can be: `√2 × √8` is `4`, `sin(π/6)` is
//! `1/2`, `ln(e^5)` is `5`. Anything else is kept as the expression
//! that makes it, and only that expression is ever turned into digits.
//!
//! Its digits come from interval arithmetic: the expression is worked
//! out as a pair of binary fractions, one at most the value and one at
//! least it, rounding each the safe way at every step, so the true
//! value is always between them. The digits the two agree on are the
//! value's, and are written followed by `…`, cut and not rounded, as a
//! long fraction is. If they do not agree the expression is worked
//! again with twice the bits. A value that sits exactly on a digit
//! (an expression that is really `1`, which this file did not see is
//! `1`) never shows agreeing digits; after the last try it is written
//! as the shortest decimal between the two ends and marked `≈`.
//!
//! No floating point is used anywhere in here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Int = std.math.big.int.Managed;

pub const Error = error{
    /// The text is not an expression. `Parser.at` is where it stopped.
    Syntax,
    DivideByZero,
    /// The answer is not a real number: the square root or logarithm
    /// of a negative number, `asin(2)`, `tan(π/2)`, `(-8)^(1/2)`.
    NotReal,
    /// A step had to tell a value from zero (to divide by it, or to
    /// know which side of a function's edge it is) and could not,
    /// with as many bits as this will work to: `1/(sin(1)^2 +
    /// cos(1)^2 - 1)`, whose divisor is zero but not found to be.
    Undecidable,
    /// The answer, or a step on the way to it, is too large to hold:
    /// past `iv_max_bits` bits either way (`9^9^9^9`), `e` to a power
    /// past `exp_limit` (`exp(10^9)`), or a number written with more
    /// than `max_bits` bits (`1e999999999`).
    TooLarge,
    /// The sum says `ans`, and there is no answer before it for `ans`
    /// to be (`evalWith` was given none).
    NoAnswer,
    OutOfMemory,
};

/// The size an exact value may reach: 400,000 bits is about 120,000
/// decimal digits. A whole power is checked against it before it is
/// worked out; one past it is kept as the power (`iv_max_bits`).
pub const max_bits = 400_000;

/// How large (or small) a value worked out as an interval may be: its
/// size in bits, either way. A whole power whose exact value would pass
/// `max_bits` (`2^(10^7)`, `(1 + 1/1e9)^1e9`) is worked out this way,
/// as a binary fraction of a few hundred bits times a power of two, and
/// written in digits with an exponent; it never becomes a whole number
/// of that size. 2^40 bits keeps the sum of two such exponents far
/// inside an i64, and the extra bits repeated squaring costs (about the
/// exponent's own length, 40 at most) small beside the answer's.
const iv_max_bits: i64 = 1 << 40;

/// The largest `r` of `e^r` this works out: `e^100000` is about
/// 144,000 bits, inside `max_bits`.
const exp_limit = 100_000;

/// The largest angle, in bits, trigonometry is taken of. Reducing it
/// takes `π` to this many bits more than the answer.
const trig_bits = 20_000;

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

    fn isOne(x: Num) bool {
        return x.n.toConst().orderAgainstScalar(1) == .eq and x.isWhole();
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

fn ratio(a: Allocator, n: i64, d: i64) Error!Num {
    return reduced(a, try Int.initSet(a, n), try Int.initSet(a, d));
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

fn absNum(a: Allocator, x: Num) Error!Num {
    return if (x.negative()) neg(a, x) else x;
}

/// `x` against `y`.
fn order(a: Allocator, x: Num, y: Num) Error!std.math.Order {
    var l = try Int.init(a);
    try l.mul(&x.n, &y.d);
    var r = try Int.init(a);
    try r.mul(&y.n, &x.d);
    return l.order(r);
}

/// `x` to the power `y`, where `y` is a whole number of either sign.
pub fn pow(a: Allocator, x: Num, y: Num) Error!Num {
    std.debug.assert(y.isWhole());
    const e_abs: u32 = y.n.toConst().abs().toInt(u32) catch {
        // Only 0, 1 and -1 have powers this large that can be held.
        if (x.isZero() or (x.isWhole() and x.n.toConst().abs().orderAgainstScalar(1) == .eq)) {
            if (x.isZero()) return if (y.negative()) Error.DivideByZero else Num.fromInt(a, 0);
            const odd = y.n.isOdd();
            return Num.fromInt(a, if (x.negative() and odd) -1 else 1);
        }
        return Error.TooLarge;
    };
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

/// `x^k` for a fraction `x` and a whole `k`: exact, or, when the exact
/// answer would be larger than `max_bits`, kept as the power to be
/// worked out in digits. `(1 + 1/1e9)^1e9` is a fraction of billions of
/// digits; its first thirty are still there to be had.
fn powWhole(a: Allocator, x: Num, k: Num) Error!Val {
    if (pow(a, x, k)) |q| return rational(q) else |err| if (err != Error.TooLarge) return err;
    return powTree(a, rational(x), k);
}

/// `x^k` kept as a whole power, `k` a whole number that fits an i64.
fn powTree(a: Allocator, x: Val, k: Num) Error!Val {
    const n = k.n.toConst().toInt(i64) catch return Error.TooLarge;
    return treeVal(a, .{ .powi = .{ .x = try toNode(a, x), .n = n } });
}

/// `n = out² × rest`, with the squares of small factors taken out of
/// `rest`. A square factor left in a very large `rest` only means less
/// is simplified; nothing is wrong because of it.
fn squareSplit(a: Allocator, n_in: *const Int) Error!struct { out: Int, rest: Int } {
    var rest = try n_in.cloneWithDifferentAllocator(a);
    var out = try Int.initSet(a, 1);
    var q = try Int.init(a);
    var r = try Int.init(a);
    var pp = try Int.init(a);
    var f: u64 = 2;
    while (f < 1000) : (f += if (f == 2) 1 else 2) {
        if (rest.toConst().orderAgainstScalar(f * f) == .lt) break;
        try pp.set(f * f);
        while (true) {
            try q.divTrunc(&r, &rest, &pp);
            if (!r.eqlZero()) break;
            std.mem.swap(Int, &rest, &q);
            var t = try Int.init(a);
            try t.mul(&out, &(try Int.initSet(a, f)));
            out = t;
        }
    }
    // What is left may be a square itself.
    var s = try Int.init(a);
    s.sqrt(&rest) catch return Error.OutOfMemory;
    var s2 = try Int.init(a);
    try s2.mul(&s, &s);
    if (s2.order(rest) == .eq) {
        var t = try Int.init(a);
        try t.mul(&out, &s);
        return .{ .out = t, .rest = try Int.initSet(a, 1) };
    }
    return .{ .out = out, .rest = rest };
}

/// The whole `k`th root of `n` (`n` at least 1), if it has one.
fn exactRoot(a: Allocator, n: *const Int, k: u32) Error!?Int {
    if (n.toConst().orderAgainstScalar(1) == .eq) return try Int.initSet(a, 1);
    const bits = n.bitCountAbs();
    if (bits < k) return null; // 2^k > n: no root but 1
    // Newton's method from above: x' = ((k-1)x + n / x^(k-1)) / k
    // goes down to the floor of the root and stops.
    var x = try Int.initSet(a, 1);
    try x.shiftLeft(&x, (bits + k - 1) / k);
    const kk = try Int.initSet(a, k);
    const k1 = try Int.initSet(a, k - 1);
    while (true) {
        var xp = try Int.init(a);
        try xp.pow(&x, k - 1);
        var q = try Int.init(a);
        var r = try Int.init(a);
        try q.divFloor(&r, n, &xp);
        var t = try Int.init(a);
        try t.mul(&x, &k1);
        try t.add(&t, &q);
        var y = try Int.init(a);
        try y.divFloor(&r, &t, &kk);
        if (y.order(x) != .lt) break;
        x = y;
    }
    var back = try Int.init(a);
    try back.pow(&x, k);
    if (back.order(n.*) == .eq) return x;
    return null;
}

/// `x = base^k` with `k` as large as can be found: `8` is `2^3`,
/// `4/9` is `(2/3)^2`, `10^20` is `10^20`. `x` positive and not 1.
fn perfectPower(a: Allocator, x: Num) Error!struct { base: Num, k: u32 } {
    const primes = [_]u32{ 2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47, 53, 59, 61, 67, 71, 73, 79, 83, 89, 97, 101, 103, 107, 109, 113, 127, 131, 137, 139, 149, 151, 157, 163, 167, 173, 179, 181, 191, 193, 197, 199 };
    var n = x.n;
    var d = x.d;
    var k: u32 = 1;
    // Roots of numbers this long take a while to find, and none are
    // looked for: that only leaves ln 10^100000 unsimplified.
    if (@max(n.bitCountAbs(), d.bitCountAbs()) > 8192) return .{ .base = x, .k = 1 };
    for (primes) |p| {
        while (@max(n.bitCountAbs(), d.bitCountAbs()) >= p) {
            const rn = (try exactRoot(a, &n, p)) orelse break;
            const rd = (try exactRoot(a, &d, p)) orelse break;
            n = rn;
            d = rd;
            k *= p;
        }
    }
    return .{ .base = .{ .n = n, .d = d }, .k = k };
}

// --------------------------------------------------------------- values
//
// A value is `q × irr`: an exact fraction times one of a few kinds of
// number. `q` is never zero unless `irr` is `one`.

pub const Func = enum { sqrt, exp, ln, log, sin, cos, tan, asin, acos, atan, abs };

pub const Irr = union(enum) {
    /// Plain `q`.
    one,
    pi,
    /// `√n`, `n` a whole number above 1 with its small square factors
    /// taken out into `q`.
    sqrt: Int,
    /// `e^r`, `r` not zero, at most `exp_limit` either way.
    exp: Num,
    /// `ln r`, `r` above 1 and not a power of anything smaller
    /// (`ln 8` is `3 ln 2`; `ln(1/2)` is `-ln 2`).
    ln: Num,
    /// Anything else: the expression that makes it.
    tree: *const Node,
};

pub const Val = struct {
    q: Num,
    irr: Irr = .one,

    pub fn isRational(v: Val) bool {
        return v.irr == .one;
    }
};

/// An expression kept to be worked out in digits. Leaves are values
/// that are not trees.
pub const Node = struct {
    depth: u32,
    op: union(enum) {
        leaf: Val,
        add: [2]*const Node,
        mul: [2]*const Node,
        div: [2]*const Node,
        /// A whole power.
        powi: struct { x: *const Node, n: i64 },
        /// A power that is a fraction, not whole: a real root.
        powq: struct { x: *const Node, y: Num },
        func: struct { f: Func, x: *const Node },
    },
};

/// How deep an expression may be: each level is a step of recursion
/// when it is worked out.
const max_node_depth = 400;

fn mkNode(a: Allocator, op: @FieldType(Node, "op")) Error!*const Node {
    var depth: u32 = 0;
    switch (op) {
        .leaf => {},
        .add, .mul, .div => |kids| depth = @max(kids[0].depth, kids[1].depth),
        .powi => |p| depth = p.x.depth,
        .powq => |p| depth = p.x.depth,
        .func => |f| depth = f.x.depth,
    }
    if (depth + 1 > max_node_depth) return Error.TooLarge;
    const n = try a.create(Node);
    n.* = .{ .depth = depth + 1, .op = op };
    return n;
}

fn rational(q: Num) Val {
    return .{ .q = q };
}

fn ratVal(a: Allocator, n: i64, d: i64) Error!Val {
    return rational(try ratio(a, n, d));
}

/// The node for `v.irr` alone (its `q` taken as 1).
fn irrNode(a: Allocator, v: Val) Error!*const Node {
    return switch (v.irr) {
        .tree => |t| t,
        else => mkNode(a, .{ .leaf = .{ .q = try Num.fromInt(a, 1), .irr = v.irr } }),
    };
}

/// The node for all of `v`.
fn toNode(a: Allocator, v: Val) Error!*const Node {
    switch (v.irr) {
        .tree => |t| {
            if (v.q.isOne()) return t;
            return mkNode(a, .{ .mul = .{ try mkNode(a, .{ .leaf = rational(v.q) }), t } });
        },
        else => return mkNode(a, .{ .leaf = v }),
    }
}

fn treeVal(a: Allocator, op: @FieldType(Node, "op")) Error!Val {
    return .{ .q = try Num.fromInt(a, 1), .irr = .{ .tree = try mkNode(a, op) } };
}

/// The value a node stands for, as a value: a leaf is its value.
fn nodeVal(a: Allocator, n: *const Node) Error!Val {
    return switch (n.op) {
        .leaf => |v| v,
        else => .{ .q = try Num.fromInt(a, 1), .irr = .{ .tree = n } },
    };
}

fn fnTree(a: Allocator, f: Func, x: Val) Error!Val {
    return treeVal(a, .{ .func = .{ .f = f, .x = try toNode(a, x) } });
}

/// `v` as `q × b^c`, when it is a fraction to a fractional power
/// kept as `e^(c ln b)`: what `2^(1/3)` is.
fn expLn(v: Val) ?struct { b: Num, c: Num } {
    if (v.irr != .tree) return null;
    const f = switch (v.irr.tree.op) {
        .func => |f| f,
        else => return null,
    };
    if (f.f != .exp) return null;
    const l = switch (f.x.op) {
        .leaf => |l| l,
        else => return null,
    };
    if (l.irr != .ln) return null;
    return .{ .b = l.irr.ln, .c = l.q };
}

fn nodeEql(x: *const Node, y: *const Node) bool {
    if (x == y) return true;
    if (std.meta.activeTag(x.op) != std.meta.activeTag(y.op)) return false;
    return switch (x.op) {
        .leaf => |v| v.q.eql(y.op.leaf.q) and irrEql(v.irr, y.op.leaf.irr),
        .add => |k| nodeEql(k[0], y.op.add[0]) and nodeEql(k[1], y.op.add[1]),
        .mul => |k| nodeEql(k[0], y.op.mul[0]) and nodeEql(k[1], y.op.mul[1]),
        .div => |k| nodeEql(k[0], y.op.div[0]) and nodeEql(k[1], y.op.div[1]),
        .powi => |p| p.n == y.op.powi.n and nodeEql(p.x, y.op.powi.x),
        .powq => |p| p.y.eql(y.op.powq.y) and nodeEql(p.x, y.op.powq.x),
        .func => |f| f.f == y.op.func.f and nodeEql(f.x, y.op.func.x),
    };
}

fn irrEql(x: Irr, y: Irr) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    return switch (x) {
        .one, .pi => true,
        .sqrt => |n| n.order(y.sqrt) == .eq,
        .exp => |r| r.eql(y.exp),
        .ln => |r| r.eql(y.ln),
        .tree => |t| nodeEql(t, y.tree),
    };
}

fn checkExp(a: Allocator, r: Num) Error!void {
    var lim = try Int.initSet(a, exp_limit);
    try lim.mul(&lim, &r.d);
    if (r.n.toConst().abs().order(lim.toConst()) == .gt) return Error.TooLarge;
}

fn expRat(a: Allocator, r: Num) Error!Val {
    if (r.isZero()) return rational(try Num.fromInt(a, 1));
    try checkExp(a, r);
    return .{ .q = try Num.fromInt(a, 1), .irr = .{ .exp = r } };
}

/// `√n` for a whole `n` at least 1, its squares taken out.
fn sqrtInt(a: Allocator, n: *const Int) Error!Val {
    const s = try squareSplit(a, n);
    const q = try reduced(a, s.out, try Int.initSet(a, 1));
    if (s.rest.toConst().orderAgainstScalar(1) == .eq) return rational(q);
    return .{ .q = q, .irr = .{ .sqrt = s.rest } };
}

pub fn vNeg(a: Allocator, x: Val) Error!Val {
    return .{ .q = try neg(a, x.q), .irr = x.irr };
}

pub fn vAdd(a: Allocator, x: Val, y: Val) Error!Val {
    if (x.q.isZero()) return y;
    if (y.q.isZero()) return x;
    if (irrEql(x.irr, y.irr)) {
        const q = try add(a, x.q, y.q);
        if (q.isZero()) return rational(q);
        return .{ .q = q, .irr = x.irr };
    }
    return treeVal(a, .{ .add = .{ try toNode(a, x), try toNode(a, y) } });
}

pub fn vSub(a: Allocator, x: Val, y: Val) Error!Val {
    return vAdd(a, x, try vNeg(a, y));
}

pub fn vMul(a: Allocator, x: Val, y: Val) Error!Val {
    if (x.q.isZero()) return x;
    if (y.q.isZero()) return y;
    const q = try mul(a, x.q, y.q);
    if (x.irr == .one) return .{ .q = q, .irr = y.irr };
    if (y.irr == .one) return .{ .q = q, .irr = x.irr };
    if (x.irr == .sqrt and y.irr == .sqrt) {
        // √a × √b = √(ab), its squares taken out again: √2 × √8 = 4.
        var n = try Int.init(a);
        try n.mul(&x.irr.sqrt, &y.irr.sqrt);
        if (tooLarge(&n)) return Error.TooLarge;
        return vMul(a, rational(q), try sqrtInt(a, &n));
    }
    if (x.irr == .exp and y.irr == .exp) {
        // e^a × e^b = e^(a+b).
        const r = try add(a, x.irr.exp, y.irr.exp);
        return vMul(a, rational(q), try expRat(a, r));
    }
    if (expLn(x)) |ex| if (expLn(y)) |ey| if (ex.b.eql(ey.b)) {
        // b^c × b^d = b^(c+d): 2^(1/3) × 2^(2/3) = 2.
        return vMul(a, rational(q), try powRat(a, ex.b, try add(a, ex.c, ey.c)));
    };
    return .{ .q = q, .irr = .{ .tree = try mkNode(a, .{ .mul = .{ try irrNode(a, x), try irrNode(a, y) } }) } };
}

pub fn vDiv(a: Allocator, x: Val, y: Val) Error!Val {
    if (y.q.isZero()) return Error.DivideByZero;
    if (x.q.isZero()) return x;
    // The same kind of number over itself: π/π is 1.
    if (irrEql(x.irr, y.irr)) return rational(try div(a, x.q, y.q));
    const q = try div(a, x.q, y.q);
    if (expLn(x)) |ex| if (expLn(y)) |ey| if (ex.b.eql(ey.b)) {
        return vMul(a, rational(q), try powRat(a, ex.b, try sub(a, ex.c, ey.c)));
    };
    switch (y.irr) {
        .one => return .{ .q = q, .irr = x.irr },
        // 1/√n = √n/n.
        .sqrt => |n| return vMul(a, .{ .q = q, .irr = x.irr }, .{ .q = try reduced(a, try Int.initSet(a, 1), try n.cloneWithDifferentAllocator(a)), .irr = y.irr }),
        // 1/e^r = e^-r.
        .exp => |r| return vMul(a, .{ .q = q, .irr = x.irr }, try expRat(a, try neg(a, r))),
        .pi, .ln, .tree => {
            const top: *const Node = if (x.irr == .one) try mkNode(a, .{ .leaf = rational(try Num.fromInt(a, 1)) }) else try irrNode(a, x);
            return .{ .q = q, .irr = .{ .tree = try mkNode(a, .{ .div = .{ top, try irrNode(a, y) } }) } };
        },
    }
}

/// `x^k` for a whole `k`.
fn vPowWhole(a: Allocator, x: Val, k_num: Num) Error!Val {
    if (x.irr == .one) return powWhole(a, x.q, k_num);
    if (k_num.isZero()) return rational(try Num.fromInt(a, 1));
    const k = k_num.n.toConst().toInt(i64) catch return Error.TooLarge;
    if (k < 0) return vDiv(a, rational(try Num.fromInt(a, 1)), try vPowWhole(a, x, try neg(a, k_num)));
    // A power of e is e to a multiple, which has its own bound; any other
    // power too large to be exact is kept as the power.
    const q = pow(a, x.q, k_num) catch |err| {
        if (err == Error.TooLarge and x.irr != .exp) return powTree(a, x, k_num);
        return err;
    };
    switch (x.irr) {
        .one => unreachable,
        .sqrt => |n| {
            // (√n)^k = n^(k/2), times √n if k is odd.
            const half = pow(a, .{ .n = n, .d = try Int.initSet(a, 1) }, try Num.fromInt(a, @divFloor(k, 2))) catch |err| {
                if (err == Error.TooLarge) return powTree(a, x, k_num);
                return err;
            };
            const v = try vMul(a, rational(q), rational(half));
            if (@mod(k, 2) == 1) return vMul(a, v, .{ .q = try Num.fromInt(a, 1), .irr = x.irr });
            return v;
        },
        .exp => |r| return vMul(a, rational(q), try expRat(a, try mul(a, r, k_num))),
        .pi, .ln, .tree => {
            if (k == 1) return x;
            // (b^c)^k = b^(ck): (2^(1/3))^3 = 2.
            if (expLn(x)) |el| return vMul(a, rational(q), try powRat(a, el.b, try mul(a, el.c, k_num)));
            return .{ .q = q, .irr = .{ .tree = try mkNode(a, .{ .powi = .{ .x = try irrNode(a, x), .n = k } }) } };
        },
    }
}

/// `x^y` for fractions: exact where there is an exact answer.
fn powRat(a: Allocator, x: Num, y: Num) Error!Val {
    if (y.isWhole()) return powWhole(a, x, y);
    if (x.isZero()) {
        if (y.negative()) return Error.DivideByZero;
        return rational(x);
    }
    if (x.negative()) {
        // An odd root of a negative number is negative: (-8)^(1/3) is
        // -2. An even one is not a real number.
        if (y.d.isEven()) return Error.NotReal;
        const v = try powRat(a, try neg(a, x), y);
        return if (y.n.isOdd()) vNeg(a, v) else v;
    }
    if (x.isOne()) return rational(x);
    // x = b^k, so x^y = b^(ky), whose denominator may be smaller.
    const pp = try perfectPower(a, x);
    const ky = try mul(a, y, try Num.fromInt(a, pp.k));
    if (ky.isWhole()) return powWhole(a, pp.base, ky);
    if (ky.d.toConst().orderAgainstScalar(2) == .eq) {
        // b^(m/2) = (√b)^m.
        const m = try reduced(a, try ky.n.cloneWithDifferentAllocator(a), try Int.initSet(a, 1));
        return vPowWhole(a, try sqrtVal(a, rational(pp.base)), m);
    }
    // e^(ky ln b), kept as that: not to be simplified again into this.
    const l = try vMul(a, rational(ky), try lnRat(a, pp.base));
    return fnTree(a, .exp, l);
}

/// `ln r` for a positive fraction `r`.
fn lnRat(a: Allocator, r: Num) Error!Val {
    if (r.isOne()) return rational(try Num.fromInt(a, 0));
    if (try order(a, r, try Num.fromInt(a, 1)) == .lt) {
        return vNeg(a, try lnRat(a, try div(a, try Num.fromInt(a, 1), r)));
    }
    const pp = try perfectPower(a, r);
    return .{ .q = try Num.fromInt(a, pp.k), .irr = .{ .ln = pp.base } };
}

pub fn sqrtVal(a: Allocator, x: Val) Error!Val {
    if (x.q.isZero()) return x;
    if (x.irr == .one) {
        if (x.q.negative()) return Error.NotReal;
        // √(n/d) = √n / √d, each with its squares out, and √d = √(dd)/dd.
        const vn = try sqrtInt(a, &x.q.n);
        const vd = try sqrtInt(a, &x.q.d);
        return vDiv(a, vn, vd);
    }
    if (x.irr == .tree) {
        if (x.q.negative()) return fnTree(a, .sqrt, x);
        return vMul(a, try sqrtVal(a, rational(x.q)), try fnTree(a, .sqrt, .{ .q = try Num.fromInt(a, 1), .irr = x.irr }));
    }
    // π, √n, e^r and ln r (r above 1) are all positive.
    if (x.q.negative()) return Error.NotReal;
    const sq = try sqrtVal(a, rational(x.q));
    if (x.irr == .exp) return vMul(a, sq, try expRat(a, try div(a, x.irr.exp, try Num.fromInt(a, 2))));
    return vMul(a, sq, try fnTree(a, .sqrt, .{ .q = try Num.fromInt(a, 1), .irr = x.irr }));
}

pub fn expVal(a: Allocator, x: Val) Error!Val {
    switch (x.irr) {
        .one => return expRat(a, x.q),
        // e^(c ln b) = b^c.
        .ln => |b| return powRat(a, b, x.q),
        else => return fnTree(a, .exp, x),
    }
}

pub fn lnVal(a: Allocator, x: Val) Error!Val {
    switch (x.irr) {
        .one => {
            if (x.q.isZero() or x.q.negative()) return Error.NotReal;
            return lnRat(a, x.q);
        },
        .tree => {
            // ln(q b^c) = ln q + c ln b.
            if (expLn(x)) |el| if (!x.q.negative()) return vAdd(a, try lnRat(a, x.q), try vMul(a, rational(el.c), try lnRat(a, el.b)));
            return fnTree(a, .ln, x);
        },
        else => {},
    }
    if (x.q.negative()) return Error.NotReal;
    const lq = try lnRat(a, x.q);
    return switch (x.irr) {
        // ln(q e^r) = ln q + r.
        .exp => |r| vAdd(a, lq, rational(r)),
        // ln(q √n) = ln q + ln(n)/2.
        .sqrt => |n| vAdd(a, lq, try vMul(a, try ratVal(a, 1, 2), try lnRat(a, .{ .n = n, .d = try Int.initSet(a, 1) }))),
        else => if (x.q.isOne()) fnTree(a, .ln, x) else vAdd(a, lq, try fnTree(a, .ln, .{ .q = try Num.fromInt(a, 1), .irr = x.irr })),
    };
}

pub fn logVal(a: Allocator, x: Val) Error!Val {
    // ln x / ln 10, which is whole when x is a power of ten: ln 1000 is
    // 3 ln 10.
    return vDiv(a, try lnVal(a, x), try lnRat(a, try Num.fromInt(a, 10)));
}

/// The sign of `v`; a tree's is worked out.
fn signOf(a: Allocator, v: Val) Error!i32 {
    if (v.q.isZero()) return 0;
    const s: i32 = if (v.q.negative()) -1 else 1;
    if (v.irr != .tree) return s;
    return s * try treeSign(a, v.irr.tree);
}

pub fn vPow(a: Allocator, x: Val, y: Val) Error!Val {
    if (y.irr == .one) {
        if (y.q.isWhole()) return vPowWhole(a, x, y.q);
        switch (x.irr) {
            .one => return powRat(a, x.q, y.q),
            .sqrt => |n| if (!x.q.negative()) {
                // (q√n)^y = q^y n^(y/2).
                return vMul(a, try powRat(a, x.q, y.q), try powRat(a, .{ .n = n, .d = try Int.initSet(a, 1) }, try div(a, y.q, try Num.fromInt(a, 2))));
            },
            .exp => |r| if (!x.q.negative()) {
                return vMul(a, try powRat(a, x.q, y.q), try expVal(a, rational(try mul(a, r, y.q))));
            },
            .tree => if (expLn(x)) |el| if (!x.q.negative()) {
                return vMul(a, try powRat(a, x.q, y.q), try powRat(a, el.b, try mul(a, el.c, y.q)));
            },
            else => {},
        }
        if (y.q.d.toConst().orderAgainstScalar(2) == .eq) {
            const m = try reduced(a, try y.q.n.cloneWithDifferentAllocator(a), try Int.initSet(a, 1));
            return vPowWhole(a, try sqrtVal(a, x), m);
        }
        if (x.irr == .tree) return treeVal(a, .{ .powq = .{ .x = try toNode(a, x), .y = y.q } });
        // π, √n, e^r, ln r are positive: the sign is q's.
        if (x.q.negative()) {
            if (y.q.d.isEven()) return Error.NotReal;
            const v = try vPow(a, try vNeg(a, x), y);
            return if (y.q.n.isOdd()) vNeg(a, v) else v;
        }
        return expVal(a, try vMul(a, y, try lnVal(a, x)));
    }
    // A power that is not a fraction: x^y = e^(y ln x), x above zero.
    if (x.irr == .one) {
        if (x.q.isZero()) {
            const s = try signOf(a, y);
            if (s < 0) return Error.DivideByZero;
            return x;
        }
        if (x.q.negative()) return Error.NotReal;
    }
    if (x.irr == .exp and x.q.isOne()) return expVal(a, try vMul(a, rational(x.irr.exp), y));
    return expVal(a, try vMul(a, y, try lnVal(a, x)));
}

/// `sin(m·π/12)` where it is a fraction or a fraction times √2 or √3:
/// the multiples of 30° and of 45°. `c` is the multiple of π.
fn sinTable(a: Allocator, c: Num) Error!?Val {
    // c mod 2, then twelfths of π.
    var two_d = try Int.init(a);
    try two_d.shiftLeft(&c.d, 1);
    var q = try Int.init(a);
    var r = try Int.init(a);
    try q.divFloor(&r, &c.n, &two_d); // r = n mod 2d, so r/d = c mod 2
    var t12 = try Int.init(a);
    try t12.mul(&r, &(try Int.initSet(a, 12)));
    try q.divFloor(&r, &t12, &c.d);
    if (!r.eqlZero()) return null;
    const t = q.toConst().toInt(u32) catch return null; // 0..23
    if (t % 2 != 0 and t % 3 != 0) return null; // 15°, 75°, ...: not one kind
    const u = t % 12;
    const sign: i64 = if (t >= 12) -1 else 1;
    const v: Val = switch (u) {
        0 => try ratVal(a, 0, 1),
        2, 10 => try ratVal(a, sign, 2),
        6 => try ratVal(a, sign, 1),
        3, 9 => .{ .q = try ratio(a, sign, 2), .irr = .{ .sqrt = try Int.initSet(a, 2) } },
        4, 8 => .{ .q = try ratio(a, sign, 2), .irr = .{ .sqrt = try Int.initSet(a, 3) } },
        else => unreachable,
    };
    return v;
}

pub fn sinVal(a: Allocator, x: Val) Error!Val {
    if (x.q.isZero()) return x;
    if (x.irr == .pi) if (try sinTable(a, x.q)) |v| return v;
    return fnTree(a, .sin, x);
}

pub fn cosVal(a: Allocator, x: Val) Error!Val {
    if (x.q.isZero()) return ratVal(a, 1, 1);
    if (x.irr == .pi) if (try sinTable(a, try add(a, x.q, try ratio(a, 1, 2)))) |v| return v;
    return fnTree(a, .cos, x);
}

pub fn tanVal(a: Allocator, x: Val) Error!Val {
    if (x.q.isZero()) return x;
    // tan(atan y) = y for every y.
    if (x.irr == .tree and x.q.isOne()) switch (x.irr.tree.op) {
        .func => |f| if (f.f == .atan) return nodeVal(a, f.x),
        else => {},
    };
    if (x.irr == .pi) {
        if (try sinTable(a, x.q)) |s| {
            const c = (try sinTable(a, try add(a, x.q, try ratio(a, 1, 2)))).?;
            // tan at an odd multiple of π/2 has no value.
            if (c.q.isZero()) return Error.NotReal;
            return vDiv(a, s, c);
        }
    }
    return fnTree(a, .tan, x);
}

/// `asin x` where it is a multiple of π: x is 0, ±1/2, ±√2/2, ±√3/2, ±1.
fn asinTable(a: Allocator, x: Val) Error!?Val {
    if (x.q.isZero()) return x;
    const neg_x = x.q.negative();
    const mag = try absNum(a, x.q);
    var m: ?Num = null;
    switch (x.irr) {
        .one => {
            if (mag.isOne()) m = try ratio(a, 1, 2) else if (mag.eql(try ratio(a, 1, 2))) m = try ratio(a, 1, 6);
        },
        .sqrt => |n| if (mag.eql(try ratio(a, 1, 2))) {
            if (n.toConst().orderAgainstScalar(2) == .eq) m = try ratio(a, 1, 4);
            if (n.toConst().orderAgainstScalar(3) == .eq) m = try ratio(a, 1, 3);
        },
        else => {},
    }
    const c = m orelse return null;
    return .{ .q = if (neg_x) try neg(a, c) else c, .irr = .pi };
}

/// Whether `x` is known, without working it out, to be past ±1.
fn pastOne(a: Allocator, x: Val) Error!bool {
    const mag = try absNum(a, x.q);
    return switch (x.irr) {
        .one => try order(a, mag, try Num.fromInt(a, 1)) == .gt,
        // q√n > 1 when q²n > 1.
        .sqrt => |n| try order(a, try mul(a, try mul(a, mag, mag), .{ .n = n, .d = try Int.initSet(a, 1) }), try Num.fromInt(a, 1)) == .gt,
        else => false,
    };
}

pub fn asinVal(a: Allocator, x: Val) Error!Val {
    if (try pastOne(a, x)) return Error.NotReal;
    if (try asinTable(a, x)) |v| return v;
    return fnTree(a, .asin, x);
}

pub fn acosVal(a: Allocator, x: Val) Error!Val {
    if (try pastOne(a, x)) return Error.NotReal;
    if (try asinTable(a, x)) |v| return vSub(a, .{ .q = try ratio(a, 1, 2), .irr = .pi }, v);
    return fnTree(a, .acos, x);
}

pub fn atanVal(a: Allocator, x: Val) Error!Val {
    if (x.q.isZero()) return x;
    const mag = try absNum(a, x.q);
    var m: ?Num = null;
    switch (x.irr) {
        .one => if (mag.isOne()) {
            m = try ratio(a, 1, 4);
        },
        .sqrt => |n| if (n.toConst().orderAgainstScalar(3) == .eq) {
            if (mag.isOne()) m = try ratio(a, 1, 3);
            if (mag.eql(try ratio(a, 1, 3))) m = try ratio(a, 1, 6);
        },
        else => {},
    }
    if (m) |c| return .{ .q = if (x.q.negative()) try neg(a, c) else c, .irr = .pi };
    return fnTree(a, .atan, x);
}

pub fn absVal(a: Allocator, x: Val) Error!Val {
    // Every kind but a tree is positive: the sign is q's.
    if (x.irr == .tree) return fnTree(a, .abs, x);
    return .{ .q = try absNum(a, x.q), .irr = x.irr };
}

fn apply(a: Allocator, f: Func, x: Val) Error!Val {
    return switch (f) {
        .sqrt => sqrtVal(a, x),
        .exp => expVal(a, x),
        .ln => lnVal(a, x),
        .log => logVal(a, x),
        .sin => sinVal(a, x),
        .cos => cosVal(a, x),
        .tan => tanVal(a, x),
        .asin => asinVal(a, x),
        .acos => acosVal(a, x),
        .atan => atanVal(a, x),
        .abs => absVal(a, x),
    };
}

// ---------------------------------------------------------------- parse
//
//   sum      = product (('+' | '-') product)*
//   product  = signed (('*' | '/') signed)*
//   signed   = ('-' | '+') signed | power
//   power    = prefixed ('^' signed)?        2^3^2 is 2^(3^2); -2^2 is -(2^2)
//   prefixed = ('√' | name) operand | postfix
//   operand  = ('-' | '+') operand | prefixed
//   postfix  = atom ('%' | '°')*               50% is 1/2; 30° is π/6
//   atom     = number | '(' sum ')' | name '(' sum ')' | 'pi' | 'π' | 'e'
//   number   = digits ['.' digits] | '.' digits, then ['e' ['+'|'-'] digits]
//   name     = sqrt sin cos tan asin acos atan ln log exp abs
//
// `√2^2` is `(√2)^2`, and `sin x^2` is `(sin x)^2`, as `sin(x)^2` is:
// a name without brackets takes what is next and no more. There is no
// multiplying by putting things side by side: `2e3` is a number, `2e`
// and `2π` are not sums. `×`, `·` and `x` are `*`; `÷` and `:` are
// `/`; `−` is `-`. Spaces and `_` between digits are passed over. A
// comma is refused: it is a decimal mark to half the world and a
// separator to the other half.

const Name = union(enum) { func: Func, pi, e, ans };

const names = [_]struct { []const u8, Name }{
    .{ "asin", .{ .func = .asin } }, .{ "acos", .{ .func = .acos } }, .{ "atan", .{ .func = .atan } },
    .{ "sqrt", .{ .func = .sqrt } }, .{ "sin", .{ .func = .sin } },   .{ "cos", .{ .func = .cos } },
    .{ "tan", .{ .func = .tan } },   .{ "exp", .{ .func = .exp } },   .{ "abs", .{ .func = .abs } },
    .{ "log", .{ .func = .log } },   .{ "ln", .{ .func = .ln } },     .{ "pi", .pi },
    .{ "\u{03c0}", .pi },            .{ "ans", .ans },
    .{ "e", .e },
};

pub const Parser = struct {
    a: Allocator,
    src: []const u8,
    /// Where the parser is; after `Error.Syntax`, where it could not go on.
    at: usize = 0,
    depth: usize = 0,
    /// What `ans` is: the answer before this sum, exactly as it was
    /// (a fraction stays a fraction). Null: there is none, and a sum
    /// that says `ans` is refused with `Error.NoAnswer`.
    ans: ?Val = null,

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

    /// The name next, if one is, and whether a `(` follows it.
    fn name(p: *Parser) ?struct { len: usize, what: Name, call: bool } {
        p.skip();
        for (names) |n| {
            if (std.mem.startsWith(u8, p.src[p.at..], n[0])) {
                var q = p.at + n[0].len;
                while (q < p.src.len and (p.src[q] == ' ' or p.src[q] == '\t')) q += 1;
                return .{ .len = n[0].len, .what = n[1], .call = q < p.src.len and p.src[q] == '(' };
            }
        }
        return null;
    }

    fn deeper(p: *Parser) Error!void {
        p.depth += 1;
        if (p.depth > max_depth) return Error.TooLarge;
    }

    fn sum(p: *Parser) Error!Val {
        var v = try p.product();
        while (true) {
            if (p.take(&.{"+"})) {
                v = try vAdd(p.a, v, try p.product());
            } else if (p.take(&.{ "-", "\u{2212}" })) {
                v = try vSub(p.a, v, try p.product());
            } else return v;
        }
    }

    fn product(p: *Parser) Error!Val {
        var v = try p.signed();
        while (true) {
            if (p.take(&.{ "*", "\u{00d7}", "\u{00b7}", "x" })) {
                v = try vMul(p.a, v, try p.signed());
            } else if (p.take(&.{ "/", "\u{00f7}", ":" })) {
                v = try vDiv(p.a, v, try p.signed());
            } else return v;
        }
    }

    fn signed(p: *Parser) Error!Val {
        try p.deeper();
        defer p.depth -= 1;
        if (p.take(&.{ "-", "\u{2212}" })) return vNeg(p.a, try p.signed());
        if (p.take(&.{"+"})) return p.signed();
        return p.power();
    }

    fn power(p: *Parser) Error!Val {
        const base = try p.prefixed();
        if (p.take(&.{"^"})) return vPow(p.a, base, try p.signed());
        return base;
    }

    fn prefixed(p: *Parser) Error!Val {
        try p.deeper();
        defer p.depth -= 1;
        if (p.take(&.{"\u{221a}"})) return sqrtVal(p.a, try p.operand());
        if (p.name()) |n| if (n.what == .func and !n.call) {
            p.at += n.len;
            return apply(p.a, n.what.func, try p.operand());
        };
        return p.postfix();
    }

    fn operand(p: *Parser) Error!Val {
        try p.deeper();
        defer p.depth -= 1;
        if (p.take(&.{ "-", "\u{2212}" })) return vNeg(p.a, try p.operand());
        if (p.take(&.{"+"})) return p.operand();
        return p.prefixed();
    }

    fn postfix(p: *Parser) Error!Val {
        var v = try p.atom();
        while (true) {
            if (p.take(&.{"%"})) {
                v = try vDiv(p.a, v, rational(try Num.fromInt(p.a, 100)));
            } else if (p.take(&.{ "\u{00b0}", "deg" })) {
                v = try vMul(p.a, v, .{ .q = try ratio(p.a, 1, 180), .irr = .pi });
            } else return v;
        }
    }

    fn atom(p: *Parser) Error!Val {
        p.skip();
        if (p.take(&.{"("})) {
            try p.deeper();
            defer p.depth -= 1;
            const v = try p.sum();
            if (!p.take(&.{")"})) return Error.Syntax;
            return v;
        }
        if (p.name()) |n| {
            p.at += n.len;
            switch (n.what) {
                .pi => return .{ .q = try Num.fromInt(p.a, 1), .irr = .pi },
                .e => return expRat(p.a, try Num.fromInt(p.a, 1)),
                .ans => return p.ans orelse Error.NoAnswer,
                .func => |f| {
                    _ = p.take(&.{"("});
                    try p.deeper();
                    defer p.depth -= 1;
                    const v = try p.sum();
                    if (!p.take(&.{")"})) return Error.Syntax;
                    return apply(p.a, f, v);
                },
            }
        }
        return rational(try p.number());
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
pub fn eval(a: Allocator, src: []const u8, at: ?*usize) Error!Val {
    return evalWith(a, src, null, at);
}

/// The value of an expression in which `ans` is `ans`: a calculator's
/// last answer, carried exactly from one sum to the next. With `ans`
/// null a sum that says `ans` is `Error.NoAnswer`.
pub fn evalWith(a: Allocator, src: []const u8, ans: ?Val, at: ?*usize) Error!Val {
    var p: Parser = .{ .a = a, .src = src, .ans = ans };
    errdefer if (at) |x| {
        x.* = p.at;
    };
    const v = try p.sum();
    p.skip();
    if (p.at != p.src.len) return Error.Syntax;
    return v;
}

// ------------------------------------------------------------ intervals
//
// A tree is worked out as an interval: two binary fractions `m × 2^e`
// (`Dy`), one at most the value and one at least it. Every step rounds
// its low end down and its high end up, so if each step's interval
// holds every value its arguments' intervals allow, the last one holds
// the answer. Nothing here estimates an error: an interval that is too
// wide to give the digits asked for is worked again with more bits.
//
// Each step keeps `Ev.p` significant bits. The functions (exp, ln,
// sin, ...) work in fixed point inside: whole numbers that stand for
// themselves over `2^W`, each held as a low and a high one, rounded
// outwards, and summed with a bound on the rest of the series added
// to the high end (and taken from the low one where terms change
// sign).

const Dir = enum { down, up };

/// `m × 2^e`, exactly.
const Dy = struct {
    m: Int,
    e: i64,

    fn isZero(d: Dy) bool {
        return d.m.eqlZero();
    }

    fn sign(d: Dy) i32 {
        if (d.m.eqlZero()) return 0;
        return if (d.m.isPositive()) 1 else -1;
    }

    /// The value is below `2^top` in size, and at least `2^(top-1)`.
    fn top(d: Dy) i64 {
        return d.e + @as(i64, @intCast(d.m.bitCountAbs()));
    }
};

/// `[lo, hi]`, which holds the value.
const Iv = struct { lo: Dy, hi: Dy };

const EvError = Error || error{NeedPrecision};

const Ev = struct {
    a: Allocator,
    /// The significant bits each step keeps.
    p: usize,
    pi: ?Iv = null,
    pi_bits: usize = 0,
    ln2: ?Iv = null,
    ln2_bits: usize = 0,

    fn int(ev: *Ev, v: anytype) EvError!Int {
        return Int.initSet(ev.a, v);
    }

    fn dy(ev: *Ev, v: anytype) EvError!Dy {
        return .{ .m = try ev.int(v), .e = 0 };
    }

    fn point(d: Dy) Iv {
        return .{ .lo = d, .hi = d };
    }

    fn negD(ev: *Ev, d: Dy) EvError!Dy {
        var m = try d.m.cloneWithDifferentAllocator(ev.a);
        m.negate();
        return .{ .m = m, .e = d.e };
    }

    fn shl(ev: *Ev, m: *const Int, s: usize) EvError!Int {
        var r = try Int.init(ev.a);
        try r.shiftLeft(m, s);
        return r;
    }

    /// `m / 2^s`, rounded the way asked (shifting right is a floor).
    fn shr(ev: *Ev, m: *const Int, s: usize, dir: Dir) EvError!Int {
        var r = try Int.init(ev.a);
        if (dir == .down) {
            try r.shiftRight(m, s);
            return r;
        }
        var nm = try m.cloneWithDifferentAllocator(ev.a);
        nm.negate();
        try r.shiftRight(&nm, s);
        r.negate();
        return r;
    }

    /// `m × 2^s` for an `s` of either sign, rounded the way asked.
    fn scale(ev: *Ev, m: *const Int, s: i64, dir: Dir) EvError!Int {
        if (s >= 0) return ev.shl(m, @intCast(s));
        return ev.shr(m, @intCast(-s), dir);
    }

    /// `x / k` for a positive `k`, rounded the way asked.
    fn divK(ev: *Ev, x: *const Int, k: *const Int, dir: Dir) EvError!Int {
        var q = try Int.init(ev.a);
        var r = try Int.init(ev.a);
        try q.divFloor(&r, x, k);
        if (dir == .up and !r.eqlZero()) try q.addScalar(&q, 1);
        return q;
    }

    fn divSmall(ev: *Ev, x: *const Int, k: u64, dir: Dir) EvError!Int {
        const kk = try ev.int(k);
        return ev.divK(x, &kk, dir);
    }

    /// `x × y / 2^w`, rounded the way asked.
    fn mulShr(ev: *Ev, x: *const Int, y: *const Int, w: usize, dir: Dir) EvError!Int {
        var t = try Int.init(ev.a);
        try t.mul(x, y);
        return ev.shr(&t, w, dir);
    }

    fn addI(ev: *Ev, x: *const Int, y: *const Int) EvError!Int {
        var r = try Int.init(ev.a);
        try r.add(x, y);
        return r;
    }

    fn subI(ev: *Ev, x: *const Int, y: *const Int) EvError!Int {
        var r = try Int.init(ev.a);
        try r.sub(x, y);
        return r;
    }

    fn pow2(ev: *Ev, w: usize) EvError!Int {
        const one = try ev.int(1);
        return ev.shl(&one, w);
    }

    /// `d` kept to `p` significant bits, rounded the way asked.
    fn round(ev: *Ev, d: Dy, p: usize, dir: Dir) EvError!Dy {
        const bits = d.m.bitCountAbs();
        if (bits <= p) return d;
        const s = bits - p;
        return .{ .m = try ev.shr(&d.m, s, dir), .e = d.e + @as(i64, @intCast(s)) };
    }

    fn roundIv(ev: *Ev, x: Iv) EvError!Iv {
        return .{ .lo = try ev.round(x.lo, ev.p, .down), .hi = try ev.round(x.hi, ev.p, .up) };
    }

    /// `x + y`, exactly.
    fn sumExact(ev: *Ev, x: Dy, y: Dy) EvError!Dy {
        const e = @min(x.e, y.e);
        const xm = try ev.shl(&x.m, @intCast(x.e - e));
        const ym = try ev.shl(&y.m, @intCast(y.e - e));
        return .{ .m = try ev.addI(&xm, &ym), .e = e };
    }

    fn mulExact(ev: *Ev, x: Dy, y: Dy) EvError!Dy {
        var m = try Int.init(ev.a);
        try m.mul(&x.m, &y.m);
        return .{ .m = m, .e = x.e + y.e };
    }

    /// `x + y` to `p` bits, rounded the way asked.
    fn addD(ev: *Ev, x: Dy, y: Dy, p: usize, dir: Dir) EvError!Dy {
        if (x.isZero()) return ev.round(y, p, dir);
        if (y.isZero()) return ev.round(x, p, dir);
        var big = x;
        var small = y;
        if (y.top() > x.top()) {
            big = y;
            small = x;
        }
        // A term far below the last bit kept is replaced by one that is
        // no nearer the answer's side: 0, or 2^floor_e the other way
        // (|small| < 2^small.top <= 2^floor_e). This keeps the exact sum
        // from being millions of bits long for 1 + 10^-1000000.
        const floor_e = big.top() - @as(i64, @intCast(p)) - 8;
        if (small.top() < floor_e) {
            const s = small.sign();
            if ((dir == .down and s > 0) or (dir == .up and s < 0)) return ev.round(big, p, dir);
            small = .{ .m = try ev.int(s), .e = floor_e };
        }
        return ev.round(try ev.sumExact(big, small), p, dir);
    }

    fn cmp(ev: *Ev, x: Dy, y: Dy) EvError!std.math.Order {
        const sx = x.sign();
        const sy = y.sign();
        if (sx != sy) return std.math.order(sx, sy);
        if (sx == 0) return .eq;
        const tx = x.top();
        const ty = y.top();
        if (tx != ty) {
            const o = std.math.order(tx, ty);
            return if (sx > 0) o else o.invert();
        }
        const d = try ev.sumExact(x, try ev.negD(y));
        return std.math.order(d.sign(), 0);
    }

    fn minD(ev: *Ev, x: Dy, y: Dy) EvError!Dy {
        return if (try ev.cmp(x, y) == .gt) y else x;
    }

    fn maxD(ev: *Ev, x: Dy, y: Dy) EvError!Dy {
        return if (try ev.cmp(x, y) == .lt) y else x;
    }

    /// `x / y` (`y` not zero) to `p` bits, rounded the way asked.
    fn divD(ev: *Ev, x: Dy, y: Dy, p: usize, dir: Dir) EvError!Dy {
        if (x.isZero()) return x;
        const bx: i64 = @intCast(x.m.bitCountAbs());
        const by: i64 = @intCast(y.m.bitCountAbs());
        const s: i64 = @max(0, @as(i64, @intCast(p)) + 2 + by - bx);
        const num = try ev.shl(&x.m, @intCast(s));
        var q = try Int.init(ev.a);
        var r = try Int.init(ev.a);
        try q.divFloor(&r, &num, &y.m);
        if (dir == .up and !r.eqlZero()) try q.addScalar(&q, 1);
        return ev.round(.{ .m = q, .e = x.e - s - y.e }, p, dir);
    }

    /// Whole numbers this far from zero, in bits, mean a value too
    /// large (or small) to hold. Both ends past it: the value is; one
    /// end only: the interval is too wide to say.
    fn checkSize(ev: *Ev, x: Iv) EvError!Iv {
        _ = ev;
        const lim: i64 = iv_max_bits;
        const lo_big = !x.lo.isZero() and x.lo.top() > lim;
        const hi_big = !x.hi.isZero() and x.hi.top() > lim;
        const lo_small = !x.lo.isZero() and x.lo.top() < -lim;
        const hi_small = !x.hi.isZero() and x.hi.top() < -lim;
        if (!(lo_big or hi_big or lo_small or hi_small)) return x;
        if (x.lo.sign() == x.hi.sign() and ((lo_big and hi_big) or (lo_small and hi_small))) return Error.TooLarge;
        return error.NeedPrecision;
    }

    /// The bits after the point a value of size `2^top` begins with
    /// zeros, which a function near zero works with on top of its own.
    /// A value nearer zero than `max_bits` bits (`sin(2^-(10^7))`) is
    /// refused rather than worked out in millions of bits.
    fn nearZero(ev: *Ev, top: i64) EvError!usize {
        _ = ev;
        if (top >= 0) return 0;
        if (-top > max_bits) return Error.TooLarge;
        return @intCast(-top);
    }

    // ---- interval arithmetic

    fn add(ev: *Ev, x: Iv, y: Iv) EvError!Iv {
        return .{ .lo = try ev.addD(x.lo, y.lo, ev.p, .down), .hi = try ev.addD(x.hi, y.hi, ev.p, .up) };
    }

    fn neg(ev: *Ev, x: Iv) EvError!Iv {
        return .{ .lo = try ev.negD(x.hi), .hi = try ev.negD(x.lo) };
    }

    fn sub(ev: *Ev, x: Iv, y: Iv) EvError!Iv {
        return ev.add(x, try ev.neg(y));
    }

    fn mul(ev: *Ev, x: Iv, y: Iv) EvError!Iv {
        const c = [4]Dy{ try ev.mulExact(x.lo, y.lo), try ev.mulExact(x.lo, y.hi), try ev.mulExact(x.hi, y.lo), try ev.mulExact(x.hi, y.hi) };
        var lo = c[0];
        var hi = c[0];
        for (c[1..]) |d| {
            lo = try ev.minD(lo, d);
            hi = try ev.maxD(hi, d);
        }
        return ev.checkSize(.{ .lo = try ev.round(lo, ev.p, .down), .hi = try ev.round(hi, ev.p, .up) });
    }

    fn div(ev: *Ev, x: Iv, y: Iv) EvError!Iv {
        if (y.lo.sign() <= 0 and y.hi.sign() >= 0) {
            if (y.lo.isZero() and y.hi.isZero()) return Error.DivideByZero;
            return error.NeedPrecision;
        }
        var lo: ?Dy = null;
        var hi: ?Dy = null;
        for ([2]Dy{ x.lo, x.hi }) |n| for ([2]Dy{ y.lo, y.hi }) |d| {
            const l = try ev.divD(n, d, ev.p, .down);
            const h = try ev.divD(n, d, ev.p, .up);
            lo = if (lo) |v| try ev.minD(v, l) else l;
            hi = if (hi) |v| try ev.maxD(v, h) else h;
        };
        return ev.checkSize(.{ .lo = lo.?, .hi = hi.? });
    }

    /// A fraction, to `p` bits after the point as well as `p`
    /// significant ones: sin(10^5000) needs the fraction of 10^5000/2π,
    /// which `p` significant bits of 10^5000 would not keep.
    fn rat(ev: *Ev, q: Num) EvError!Iv {
        const n: Dy = .{ .m = q.n, .e = 0 };
        const d: Dy = .{ .m = q.d, .e = 0 };
        const whole_bits = @as(i64, @intCast(q.n.bitCountAbs())) - @as(i64, @intCast(q.d.bitCountAbs()));
        const p = ev.p + @as(usize, @intCast(@max(0, whole_bits)));
        return .{ .lo = try ev.divD(n, d, p, .down), .hi = try ev.divD(n, d, p, .up) };
    }

    fn powInt(ev: *Ev, x: Iv, n: i64) EvError!Iv {
        var result = point(try ev.dy(1));
        var base = x;
        var k: u64 = @abs(n);
        while (k > 0) : (k >>= 1) {
            if (k & 1 == 1) result = try ev.mul(result, base);
            if (k > 1) base = try ev.mul(base, base);
        }
        if (n < 0) return ev.div(point(try ev.dy(1)), result);
        return result;
    }

    fn abs(ev: *Ev, x: Iv) EvError!Iv {
        if (x.lo.sign() >= 0) return x;
        if (x.hi.sign() <= 0) return ev.neg(x);
        const nl = try ev.negD(x.lo);
        return .{ .lo = try ev.dy(0), .hi = try ev.maxD(nl, x.hi) };
    }

    // ---- constants

    /// `atan(1/n)` (or `atanh(1/n)`), in fixed point with `w` bits:
    /// the sum of (±) x^(2k+1)/(2k+1), x = 1/n, its powers made by
    /// dividing by n² so no product is needed.
    fn atanInv(ev: *Ev, n: u64, w: usize, hyperbolic: bool) EvError![2]Int {
        const one = try ev.pow2(w);
        var plo = try ev.divSmall(&one, n, .down);
        var phi = try ev.divSmall(&one, n, .up);
        var slo = try ev.int(0);
        var shi = try ev.int(0);
        var k: u64 = 0;
        while (true) : (k += 1) {
            const tlo = try ev.divSmall(&plo, 2 * k + 1, .down);
            const thi = try ev.divSmall(&phi, 2 * k + 1, .up);
            if (thi.toConst().orderAgainstScalar(1) != .gt) {
                // The rest of the series, from this term on.
                if (hyperbolic) {
                    // All positive, each at most 1/n² of the one
                    // before (n >= 2): at most t/(1 - 1/4) < 2t.
                    try shi.add(&shi, &thi);
                    try shi.add(&shi, &thi);
                } else {
                    // Alternating and falling: at most this term, of
                    // either sign.
                    try slo.sub(&slo, &thi);
                    try shi.add(&shi, &thi);
                }
                break;
            }
            if (hyperbolic or k % 2 == 0) {
                try slo.add(&slo, &tlo);
                try shi.add(&shi, &thi);
            } else {
                try slo.sub(&slo, &thi);
                try shi.sub(&shi, &tlo);
            }
            plo = try ev.divSmall(&plo, n * n, .down);
            phi = try ev.divSmall(&phi, n * n, .up);
        }
        return .{ slo, shi };
    }

    /// π to at least `w` bits after the point: 16 atan(1/5) -
    /// 4 atan(1/239) (Machin).
    fn piIv(ev: *Ev, w: usize) EvError!Iv {
        if (ev.pi) |v| if (ev.pi_bits >= w) return v;
        const wg = w + 16;
        const a5 = try ev.atanInv(5, wg, false);
        const a239 = try ev.atanInv(239, wg, false);
        const k16 = try ev.int(16);
        const k4 = try ev.int(4);
        var lo = try Int.init(ev.a);
        var t = try Int.init(ev.a);
        try lo.mul(&a5[0], &k16);
        try t.mul(&a239[1], &k4);
        try lo.sub(&lo, &t);
        var hi = try Int.init(ev.a);
        try hi.mul(&a5[1], &k16);
        try t.mul(&a239[0], &k4);
        try hi.sub(&hi, &t);
        const e: i64 = -@as(i64, @intCast(wg));
        ev.pi = .{ .lo = .{ .m = lo, .e = e }, .hi = .{ .m = hi, .e = e } };
        ev.pi_bits = w;
        return ev.pi.?;
    }

    fn halfPi(ev: *Ev, w: usize) EvError!Iv {
        const p = try ev.piIv(w + 1);
        return .{ .lo = .{ .m = p.lo.m, .e = p.lo.e - 1 }, .hi = .{ .m = p.hi.m, .e = p.hi.e - 1 } };
    }

    /// ln 2 to at least `w` bits after the point: 2 atanh(1/3).
    fn ln2Iv(ev: *Ev, w: usize) EvError!Iv {
        if (ev.ln2) |v| if (ev.ln2_bits >= w) return v;
        const wg = w + 16;
        const s = try ev.atanInv(3, wg, true);
        const e: i64 = 1 - @as(i64, @intCast(wg));
        ev.ln2 = .{ .lo = .{ .m = s[0], .e = e }, .hi = .{ .m = s[1], .e = e } };
        ev.ln2_bits = w;
        return ev.ln2.?;
    }

    /// The whole number at most `d`.
    fn floorInt(ev: *Ev, d: Dy) EvError!Int {
        return ev.scale(&d.m, d.e, .down);
    }

    /// `d × 2^w` as a whole number, rounded the way asked.
    fn fix(ev: *Ev, d: Dy, w: usize, dir: Dir) EvError!Int {
        return ev.scale(&d.m, d.e + @as(i64, @intCast(w)), dir);
    }

    // ---- exp

    /// e^x for x in [xlo, xhi]/2^w, 0 <= x <= 1: the sum of x^k/k!.
    /// Every term rises with x: low ends from xlo, high ends from xhi.
    fn expSeries(ev: *Ev, xlo: *const Int, xhi: *const Int, w: usize) EvError![2]Int {
        const one = try ev.pow2(w);
        var tlo = one;
        var thi = one;
        var slo = one;
        var shi = one;
        var k: u64 = 1;
        while (true) : (k += 1) {
            tlo = try ev.divSmall(&(try ev.mulShr(&tlo, xlo, w, .down)), k, .down);
            thi = try ev.divSmall(&(try ev.mulShr(&thi, xhi, w, .up)), k, .up);
            if (thi.toConst().orderAgainstScalar(1) != .gt) {
                // The rest, from x^k/k! on: each term is the one before
                // times x/(j+1) <= 1/2 (x <= 1, j >= 1), so all of it is
                // at most twice this one.
                shi = try ev.addI(&shi, &thi);
                shi = try ev.addI(&shi, &thi);
                break;
            }
            slo = try ev.addI(&slo, &tlo);
            shi = try ev.addI(&shi, &thi);
        }
        return .{ slo, shi };
    }

    /// e^x for x in [xlo, xhi]/2^w, |x| <= 1. Below zero, e^x = 1/e^-x.
    fn expFix(ev: *Ev, xlo: *const Int, xhi: *const Int, w: usize) EvError![2]Int {
        if (!xlo.isPositive() and !xlo.eqlZero()) {
            const one2 = try ev.pow2(2 * w);
            var nlo = try xlo.cloneWithDifferentAllocator(ev.a);
            nlo.negate();
            if (!xhi.isPositive() or xhi.eqlZero()) {
                var nhi = try xhi.cloneWithDifferentAllocator(ev.a);
                nhi.negate();
                const s = try ev.expSeries(&nhi, &nlo, w);
                return .{ try ev.divK(&one2, &s[1], .down), try ev.divK(&one2, &s[0], .up) };
            }
            // Either side of zero: each end on its own side.
            const s = try ev.expSeries(&nlo, &nlo, w);
            return .{ try ev.divK(&one2, &s[1], .down), (try ev.expSeries(xhi, xhi, w))[1] };
        }
        return ev.expSeries(xlo, xhi, w);
    }

    /// e^x: x = k ln 2 + r, e^x = 2^k e^r, with k from x's low end. If
    /// that leaves r past ±1 (a wide x), each end is worked alone.
    fn exp(ev: *Ev, x: Iv) EvError!Iv {
        const lim = try ev.dy(exp_limit);
        const nlim = try ev.dy(-exp_limit);
        if (try ev.cmp(x.lo, lim) == .gt or try ev.cmp(x.hi, nlim) == .lt) return Error.TooLarge;
        if (try ev.cmp(x.hi, lim) == .gt or try ev.cmp(x.lo, nlim) == .lt) return error.NeedPrecision;
        if (x.lo.isZero() and x.hi.isZero()) return point(try ev.dy(1));
        const w = ev.p + 32;
        const l64 = try ev.ln2Iv(64);
        const kd = try ev.floorInt(try ev.divD(x.lo, l64.lo, 64, .down));
        const k = kd.toConst().toInt(i64) catch return Error.TooLarge;
        const kb: usize = @intCast(64 - @clz(@abs(k)));
        const wk = w + kb + 8;
        const saved = ev.p;
        ev.p = wk;
        const kl = try ev.mul(point(.{ .m = kd, .e = 0 }), try ev.ln2Iv(wk));
        const r = try ev.sub(x, kl);
        ev.p = saved;
        if (r.lo.top() > 0 or r.hi.top() > 0) {
            // e^x rises: the ends go to the ends.
            return ev.checkSize(.{ .lo = (try ev.exp(point(x.lo))).lo, .hi = (try ev.exp(point(x.hi))).hi });
        }
        const s = try ev.expFix(&(try ev.fix(r.lo, w, .down)), &(try ev.fix(r.hi, w, .up)), w);
        const e = k - @as(i64, @intCast(w));
        return ev.checkSize(.{ .lo = try ev.round(.{ .m = s[0], .e = e }, ev.p, .down), .hi = try ev.round(.{ .m = s[1], .e = e }, ev.p, .up) });
    }

    // ---- ln

    /// atanh z for z in [zlo, zhi]/2^w, 0 <= z <= 1/5: the sum of
    /// z^(2k+1)/(2k+1), every term rising with z.
    fn atanhSeries(ev: *Ev, zlo: *const Int, zhi: *const Int, w: usize) EvError![2]Int {
        const z2lo = try ev.mulShr(zlo, zlo, w, .down);
        const z2hi = try ev.mulShr(zhi, zhi, w, .up);
        var plo = try zlo.cloneWithDifferentAllocator(ev.a);
        var phi = try zhi.cloneWithDifferentAllocator(ev.a);
        var slo = try ev.int(0);
        var shi = try ev.int(0);
        var k: u64 = 0;
        while (true) : (k += 1) {
            const tlo = try ev.divSmall(&plo, 2 * k + 1, .down);
            const thi = try ev.divSmall(&phi, 2 * k + 1, .up);
            if (thi.toConst().orderAgainstScalar(1) != .gt) {
                // The rest: all positive, each at most z² <= 1/25 of
                // the one before, so less than twice this term.
                shi = try ev.addI(&shi, &thi);
                shi = try ev.addI(&shi, &thi);
                break;
            }
            slo = try ev.addI(&slo, &tlo);
            shi = try ev.addI(&shi, &thi);
            plo = try ev.mulShr(&plo, &z2lo, w, .down);
            phi = try ev.mulShr(&phi, &z2hi, w, .up);
        }
        return .{ slo, shi };
    }

    fn negI(ev: *Ev, x: *const Int) EvError!Int {
        var r = try x.cloneWithDifferentAllocator(ev.a);
        r.negate();
        return r;
    }

    /// atanh of [zlo, zhi]/2^w, |z| <= 1/5. atanh is odd and rises.
    fn atanhFix(ev: *Ev, zlo: *const Int, zhi: *const Int, w: usize) EvError![2]Int {
        const lo_neg = !zlo.isPositive() and !zlo.eqlZero();
        const hi_neg = !zhi.isPositive() and !zhi.eqlZero();
        if (!lo_neg) return ev.atanhSeries(zlo, zhi, w);
        if (hi_neg or zhi.eqlZero()) {
            const s = try ev.atanhSeries(&(try ev.negI(zhi)), &(try ev.negI(zlo)), w);
            return .{ try ev.negI(&s[1]), try ev.negI(&s[0]) };
        }
        const nl = try ev.negI(zlo);
        const l = try ev.atanhSeries(&nl, &nl, w);
        return .{ try ev.negI(&l[1]), (try ev.atanhSeries(zhi, zhi, w))[1] };
    }

    /// d = f 2^E with 3/4 <= f < 3/2; and when E is 0, the bits after
    /// the point that d - 1 begins with zeros: ln d is about d - 1.
    fn lnSplit(ev: *Ev, d: Dy) EvError!struct { e: i64, extra: usize } {
        const bits: i64 = @intCast(d.m.bitCountAbs());
        var big_e = d.e + bits - 1;
        if (bits >= 2) {
            // The top two bits 11: f >= 3/2, so it is halved.
            const t2 = try ev.shr(&d.m, @intCast(bits - 2), .down);
            if (t2.toConst().orderAgainstScalar(3) == .eq) big_e += 1;
        }
        var extra: usize = 0;
        if (big_e == 0) {
            const dm1 = try ev.sumExact(d, try ev.negD(try ev.dy(1)));
            if (!dm1.isZero()) extra = @intCast(@max(0, -dm1.top()));
        }
        return .{ .e = big_e, .extra = extra };
    }

    /// (f-1)/(f+1) 2^w for d = f 2^E, rounded the way asked. It rises
    /// with f.
    fn lnZ(ev: *Ev, d: Dy, big_e: i64, w: usize, dir: Dir) EvError!Int {
        const f = try ev.scale(&d.m, d.e - big_e + @as(i64, @intCast(w)), dir);
        const one = try ev.pow2(w);
        return ev.divK(&(try ev.shl(&(try ev.subI(&f, &one)), w)), &(try ev.addI(&f, &one)), dir);
    }

    /// ln x = 2 atanh((f-1)/(f+1)) + E ln 2, |(f-1)/(f+1)| <= 1/5. Both
    /// ends of x at once when they have the same E; else each alone.
    fn ln(ev: *Ev, x: Iv) EvError!Iv {
        if (x.hi.sign() <= 0) return Error.NotReal;
        if (x.lo.sign() <= 0) return error.NeedPrecision;
        const sl = try ev.lnSplit(x.lo);
        const sh = try ev.lnSplit(x.hi);
        if (sl.e != sh.e) return .{ .lo = (try ev.ln(point(x.lo))).lo, .hi = (try ev.ln(point(x.hi))).hi };
        const w = ev.p + 32 + @min(sl.extra, sh.extra);
        const s = try ev.atanhFix(&(try ev.lnZ(x.lo, sl.e, w, .down)), &(try ev.lnZ(x.hi, sl.e, w, .up)), w);
        const e: i64 = 1 - @as(i64, @intCast(w)); // the 2 of 2 atanh
        const two_a: Iv = .{ .lo = .{ .m = s[0], .e = e }, .hi = .{ .m = s[1], .e = e } };
        if (sl.e == 0) return ev.roundIv(two_a);
        const eb: usize = @intCast(64 - @clz(@abs(sl.e)));
        const wk = w + eb + 8;
        const saved = ev.p;
        ev.p = wk;
        const r = try ev.add(two_a, try ev.mul(point(try ev.dy(sl.e)), try ev.ln2Iv(wk)));
        ev.p = saved;
        return ev.roundIv(r);
    }

    // ---- sqrt

    fn sqrtD(ev: *Ev, d: Dy, dir: Dir) EvError!Dy {
        if (d.isZero()) return d;
        const bits = d.m.bitCountAbs();
        var s: i64 = @max(0, @as(i64, @intCast(2 * ev.p + 4)) - @as(i64, @intCast(bits)));
        if (@mod(d.e - s, 2) != 0) s += 1;
        const m = try ev.shl(&d.m, @intCast(s));
        var r = try Int.init(ev.a);
        r.sqrt(&m) catch return Error.OutOfMemory;
        if (dir == .up) {
            var r2 = try Int.init(ev.a);
            try r2.mul(&r, &r);
            if (r2.order(m) != .eq) try r.addScalar(&r, 1);
        }
        return ev.round(.{ .m = r, .e = @divExact(d.e - s, 2) }, ev.p, dir);
    }

    fn sqrt(ev: *Ev, x: Iv) EvError!Iv {
        if (x.hi.sign() < 0) return Error.NotReal;
        if (x.lo.sign() < 0) return error.NeedPrecision;
        return .{ .lo = try ev.sqrtD(x.lo, .down), .hi = try ev.sqrtD(x.hi, .up) };
    }

    // ---- sin, cos

    /// sin y (or cos y) for 0 <= y <= 0.8, y = `yf`/2^w: the sum of
    /// (-1)^k y^(2k+1)/(2k+1)! (or y^(2k)/(2k)!).
    fn sinCosSeries(ev: *Ev, yf: *const Int, w: usize, cosine: bool) EvError![2]Int {
        const y2lo = try ev.mulShr(yf, yf, w, .down);
        const y2hi = try ev.mulShr(yf, yf, w, .up);
        const first = if (cosine) try ev.pow2(w) else try yf.cloneWithDifferentAllocator(ev.a);
        var tlo = first;
        var thi = first;
        var slo = first;
        var shi = first;
        var j: u64 = 1;
        while (true) : (j += 1) {
            const k: u64 = if (cosine) (2 * j - 1) * (2 * j) else (2 * j) * (2 * j + 1);
            tlo = try ev.divSmall(&(try ev.mulShr(&tlo, &y2lo, w, .down)), k, .down);
            thi = try ev.divSmall(&(try ev.mulShr(&thi, &y2hi, w, .up)), k, .up);
            if (thi.toConst().orderAgainstScalar(1) != .gt) {
                // Alternating, each term smaller than the last (y² is
                // below 2 <= k): the rest is at most this term.
                slo = try ev.subI(&slo, &thi);
                shi = try ev.addI(&shi, &thi);
                break;
            }
            if (j % 2 == 1) {
                slo = try ev.subI(&slo, &thi);
                shi = try ev.subI(&shi, &tlo);
            } else {
                slo = try ev.addI(&slo, &tlo);
                shi = try ev.addI(&shi, &thi);
            }
        }
        return .{ slo, shi };
    }

    /// sin x (`quarter` 0) or cos x (`quarter` 1). Worked at one point
    /// d of x, then widened by x's width: sin and cos move no faster
    /// than the angle does. d = kπ/2 + y with |y| <= π/4, and sin d is
    /// ±sin y or ±cos y by k mod 4.
    fn sinCos(ev: *Ev, x: Iv, quarter: u2) EvError!Iv {
        if (@max(x.lo.top(), x.hi.top()) > trig_bits) return Error.TooLarge;
        const w = ev.p + 32;
        const one = try ev.dy(1);
        const mone = try ev.dy(-1);
        var rad = try ev.addD(x.hi, try ev.negD(x.lo), w, .up);
        if (rad.top() >= 2) return .{ .lo = mone, .hi = one };
        const d = x.lo;
        const kb: usize = @intCast(@max(0, d.top()) + 2);
        const wk = w + kb + 8;
        const h = try ev.halfPi(wk);
        // k, the nearest whole number to d/(π/2): floor(d/(π/2) + 1/2).
        const kq = try ev.divD(d, h.lo, wk, .down);
        const kd = try ev.floorInt(try ev.addD(kq, .{ .m = try ev.int(1), .e = -1 }, wk, .down));
        const saved = ev.p;
        ev.p = wk;
        const y = try ev.sub(point(d), try ev.mul(point(.{ .m = kd, .e = 0 }), h));
        ev.p = saved;
        rad = try ev.addD(rad, try ev.addD(y.hi, try ev.negD(y.lo), w, .up), w, .up);
        // Near a multiple of π/2, sin y is about y: as many more bits
        // after the point as y has zeros there.
        var wy = w;
        const ytop = @max(if (y.lo.isZero()) std.math.minInt(i64) else y.lo.top(), if (y.hi.isZero()) std.math.minInt(i64) else y.hi.top());
        if (ytop != std.math.minInt(i64) and ytop < 0) wy += try ev.nearZero(ytop);
        // The series is worked at yf/2^wy <= y.lo; the true y is within
        // y.hi - y.lo + 2^-wy of it.
        const yf = try ev.fix(y.lo, wy, .down);
        rad = try ev.addD(rad, .{ .m = try ev.int(1), .e = -@as(i64, @intCast(wy)) }, w, .up);
        var r4 = try Int.init(ev.a);
        var q4 = try Int.init(ev.a);
        try q4.divFloor(&r4, &kd, &(try ev.int(4)));
        const quad: u2 = @intCast((r4.toConst().toInt(u8) catch unreachable) +% quarter & 3);
        const negative_y = !yf.isPositive() and !yf.eqlZero();
        var ya = try yf.cloneWithDifferentAllocator(ev.a);
        ya.abs();
        var s = try ev.sinCosSeries(&ya, wy, quad % 2 == 1);
        var flip = quad >= 2;
        if (quad % 2 == 0 and negative_y) flip = !flip; // sin(-y) = -sin y
        const e = -@as(i64, @intCast(wy));
        var res: Iv = .{ .lo = .{ .m = s[0], .e = e }, .hi = .{ .m = s[1], .e = e } };
        if (flip) res = try ev.neg(res);
        _ = &s;
        res = .{ .lo = try ev.addD(res.lo, try ev.negD(rad), ev.p, .down), .hi = try ev.addD(res.hi, rad, ev.p, .up) };
        return .{ .lo = try ev.maxD(res.lo, mone), .hi = try ev.minD(res.hi, one) };
    }

    // ---- atan, asin, acos

    /// atan of [xlo, xhi]/2^w, 0 <= x <= 1: halved by
    /// atan x = 2 atan(x / (1 + √(1+x²))) until x <= 1/16, then the sum
    /// of (-1)^k x^(2k+1)/(2k+1).
    fn atanFix(ev: *Ev, xlo_in: Int, xhi_in: Int, w: usize) EvError!Iv {
        var xlo = xlo_in;
        var xhi = xhi_in;
        const one = try ev.pow2(w);
        const one2 = try ev.pow2(2 * w);
        const sixteenth = try ev.pow2(w - 4);
        var halvings: usize = 0;
        while (xhi.order(sixteenth) == .gt and halvings < 8) : (halvings += 1) {
            // x/(1 + √(1+x²)) rises with x. Low end: the root rounded
            // up makes the quotient smaller; high end the other way.
            inline for (.{ Dir.down, Dir.up }) |dir| {
                const x = if (dir == .down) xlo else xhi;
                var x2 = try Int.init(ev.a);
                try x2.mul(&x, &x);
                const under = try ev.addI(&one2, &x2);
                var root = try Int.init(ev.a);
                root.sqrt(&under) catch return Error.OutOfMemory;
                if (dir == .down) {
                    var r2 = try Int.init(ev.a);
                    try r2.mul(&root, &root);
                    if (r2.order(under) != .eq) try root.addScalar(&root, 1);
                }
                const den = try ev.addI(&one, &root);
                const g = try ev.divK(&(try ev.shl(&x, w)), &den, dir);
                if (dir == .down) xlo = g else xhi = g;
            }
        }
        const x2lo = try ev.mulShr(&xlo, &xlo, w, .down);
        const x2hi = try ev.mulShr(&xhi, &xhi, w, .up);
        var plo = xlo;
        var phi = xhi;
        var slo = try ev.int(0);
        var shi = try ev.int(0);
        var k: u64 = 0;
        while (true) : (k += 1) {
            const tlo = try ev.divSmall(&plo, 2 * k + 1, .down);
            const thi = try ev.divSmall(&phi, 2 * k + 1, .up);
            if (thi.toConst().orderAgainstScalar(1) != .gt) {
                // Alternating and falling (x < 1): the rest is at most
                // this term.
                slo = try ev.subI(&slo, &thi);
                shi = try ev.addI(&shi, &thi);
                break;
            }
            if (k % 2 == 0) {
                slo = try ev.addI(&slo, &tlo);
                shi = try ev.addI(&shi, &thi);
            } else {
                slo = try ev.subI(&slo, &thi);
                shi = try ev.subI(&shi, &tlo);
            }
            plo = try ev.mulShr(&plo, &x2lo, w, .down);
            phi = try ev.mulShr(&phi, &x2hi, w, .up);
        }
        // atan x = 2^halvings atan(x halved).
        const e = @as(i64, @intCast(halvings)) - @as(i64, @intCast(w));
        return .{ .lo = .{ .m = slo, .e = e }, .hi = .{ .m = shi, .e = e } };
    }

    fn atanPoint(ev: *Ev, d: Dy) EvError!Iv {
        if (d.isZero()) return point(d);
        if (d.sign() < 0) return ev.neg(try ev.atanPoint(try ev.negD(d)));
        const w = ev.p + 32;
        const one = try ev.dy(1);
        if (try ev.cmp(d, one) == .gt) {
            // atan x = π/2 - atan(1/x).
            const ulo = try ev.divD(one, d, w, .down);
            const uhi = try ev.divD(one, d, w, .up);
            const a = try ev.atanFix(try ev.fix(ulo, w, .down), try ev.fix(uhi, w, .up), w);
            const saved = ev.p;
            ev.p = w;
            const r = try ev.sub(try ev.halfPi(w), a);
            ev.p = saved;
            return ev.roundIv(r);
        }
        // Near 0, atan d is about d: more bits after the point.
        const wd = w + try ev.nearZero(d.top());
        return ev.roundIv(try ev.atanFix(try ev.fix(d, wd, .down), try ev.fix(d, wd, .up), wd));
    }

    /// atan rises: the ends go to the ends. Both at once when they are
    /// on the same side of 0 and within 1 of it.
    fn atan(ev: *Ev, x: Iv) EvError!Iv {
        const one = try ev.dy(1);
        if (x.lo.sign() >= 0 and try ev.cmp(x.hi, one) != .gt and !x.hi.isZero()) {
            const w = ev.p + 32;
            // Near 0, atan x is about x: more bits after the point, as
            // many as the larger end has zeros there.
            const wd = w + try ev.nearZero(x.hi.top());
            return ev.roundIv(try ev.atanFix(try ev.fix(x.lo, wd, .down), try ev.fix(x.hi, wd, .up), wd));
        }
        if (x.hi.sign() <= 0 and try ev.cmp(x.lo, try ev.dy(-1)) != .lt and !x.lo.isZero()) {
            return ev.neg(try ev.atan(try ev.neg(x)));
        }
        return .{ .lo = (try ev.atanPoint(x.lo)).lo, .hi = (try ev.atanPoint(x.hi)).hi };
    }

    /// asin d = atan(d / √(1 - d²)); ±π/2 at ±1.
    fn asinPoint(ev: *Ev, d: Dy) EvError!Iv {
        if (d.isZero()) return point(d);
        const w = ev.p + 32;
        const saved = ev.p;
        ev.p = w;
        defer ev.p = saved;
        const one = try ev.dy(1);
        const mag = if (d.sign() < 0) try ev.negD(d) else d;
        _ = try ev.nearZero(mag.top());
        if (try ev.cmp(mag, one) == .eq) {
            const h = try ev.halfPi(w);
            ev.p = saved;
            return ev.roundIv(if (d.sign() < 0) try ev.neg(h) else h);
        }
        const om = try ev.sumExact(one, try ev.negD(try ev.mulExact(d, d)));
        const t = try ev.div(point(d), try ev.sqrt(point(om)));
        const r = try ev.atan(t);
        ev.p = saved;
        return ev.roundIv(r);
    }

    fn asin(ev: *Ev, x: Iv) EvError!Iv {
        const one = try ev.dy(1);
        const mone = try ev.dy(-1);
        if (try ev.cmp(x.lo, one) == .gt or try ev.cmp(x.hi, mone) == .lt) return Error.NotReal;
        if (try ev.cmp(x.hi, one) == .gt or try ev.cmp(x.lo, mone) == .lt) return error.NeedPrecision;
        return .{ .lo = (try ev.asinPoint(x.lo)).lo, .hi = (try ev.asinPoint(x.hi)).hi };
    }

    fn acos(ev: *Ev, x: Iv) EvError!Iv {
        return ev.sub(try ev.halfPi(ev.p + 8), try ev.asin(x));
    }

    /// x^y for a fraction y that is not whole: e^(y ln x), or for x
    /// below zero and an odd denominator, ±e^(y ln -x).
    fn powQ(ev: *Ev, x: Iv, y: Num) EvError!Iv {
        if (x.lo.sign() > 0) return ev.exp(try ev.mul(try ev.rat(y), try ev.ln(x)));
        if (x.hi.sign() < 0) {
            if (y.d.isEven()) return Error.NotReal;
            const t = try ev.exp(try ev.mul(try ev.rat(y), try ev.ln(try ev.neg(x))));
            return if (y.n.isOdd()) ev.neg(t) else t;
        }
        if (x.lo.isZero() and x.hi.isZero()) {
            if (y.negative()) return Error.DivideByZero;
            return x;
        }
        return error.NeedPrecision;
    }

    /// `x` (both ends on one side of zero) as `y × 10^shift`, `y` of a
    /// size whose digits are cheap to find. A value within `max_bits`
    /// of 1 is its own `y`. One beyond, `2^(10^7)`, would be a whole
    /// number of ten million bits to write out; it is divided by a power
    /// of ten worked out as an interval, which widens `y` by a few bits
    /// (the precision loop asks for more if those cost a digit).
    fn decScaled(ev: *Ev, x: Iv) EvError!struct { y: Iv, shift: i64 } {
        const lim: i64 = max_bits + 64;
        const t = x.lo.top();
        if (@abs(t) <= lim and @abs(x.hi.top()) <= lim) return .{ .y = x, .shift = 0 };
        // log10 2 is a little over 0.30103: 10^k is at most |x|.
        const k: i64 = @divFloor((t - 1) * 30103, 100000);
        const saved = ev.p;
        ev.p = saved + 64;
        defer ev.p = saved;
        const ten = try ev.powInt(point(try ev.dy(10)), @intCast(@abs(k)));
        return .{ .y = if (k >= 0) try ev.div(x, ten) else try ev.mul(x, ten), .shift = k };
    }

    fn leaf(ev: *Ev, v: Val) EvError!Iv {
        const q = try ev.rat(v.q);
        const one = try Num.fromInt(ev.a, 1);
        const r: Iv = switch (v.irr) {
            .one => return q,
            .pi => try ev.roundIv(try ev.piIv(ev.p + 4)),
            .sqrt => |n| try ev.sqrt(try ev.rat(.{ .n = n, .d = one.d })),
            .exp => |r| try ev.exp(try ev.rat(r)),
            .ln => |r| try ev.ln(try ev.rat(r)),
            .tree => unreachable,
        };
        if (v.q.isOne()) return r;
        return ev.mul(q, r);
    }

    fn node(ev: *Ev, n: *const Node) EvError!Iv {
        return switch (n.op) {
            .leaf => |v| ev.leaf(v),
            .add => |k| ev.add(try ev.node(k[0]), try ev.node(k[1])),
            .mul => |k| ev.mul(try ev.node(k[0]), try ev.node(k[1])),
            .div => |k| ev.div(try ev.node(k[0]), try ev.node(k[1])),
            .powi => |p| ev.powInt(try ev.node(p.x), p.n),
            .powq => |p| ev.powQ(try ev.node(p.x), p.y),
            .func => |f| {
                const x = try ev.node(f.x);
                return switch (f.f) {
                    .sqrt => ev.sqrt(x),
                    .exp => ev.exp(x),
                    .ln => ev.ln(x),
                    .log => unreachable, // made into ln x / ln 10
                    .sin => ev.sinCos(x, 0),
                    .cos => ev.sinCos(x, 1),
                    .tan => ev.div(try ev.sinCos(x, 0), try ev.sinCos(x, 1)),
                    .asin => ev.asin(x),
                    .acos => ev.acos(x),
                    .atan => ev.atan(x),
                    .abs => ev.abs(x),
                };
            },
        };
    }
};

/// Bits to begin with for `figures` decimal digits, and the most this
/// will try before it says a value cannot be told apart from a digit
/// (or from zero).
fn bitsFor(figures: usize) struct { first: usize, cap: usize } {
    const first = figures * 3322 / 1000 + 24;
    return .{ .first = first, .cap = @max(4 * first, 4096) };
}

/// The sign of a tree's value: worked out until its interval is on one
/// side of zero.
fn treeSign(a: Allocator, n: *const Node) Error!i32 {
    const b = bitsFor(20);
    var ev: Ev = .{ .a = a, .p = b.first };
    while (true) {
        if (ev.node(n)) |x| {
            if (x.lo.sign() > 0) return 1;
            if (x.hi.sign() < 0) return -1;
            if (x.lo.isZero() and x.hi.isZero()) return 0;
        } else |err| switch (err) {
            error.NeedPrecision => {},
            else => |e| return e,
        }
        if (ev.p >= b.cap) return Error.Undecidable;
        ev.p = @min(2 * ev.p, b.cap);
    }
}

// --------------------------------------------------------------- write

pub const Written = struct {
    /// The value in decimal. Every digit in it is a digit of the value,
    /// unless `approx`.
    text: []const u8,
    /// Whether `text` is the whole value: it ended, or its repeating
    /// part is marked. False when it was cut (`…`) or is `approx`.
    whole: bool,
    /// `n/d` when the value is a fraction that is not a whole number and
    /// both are short enough to be worth reading; else empty.
    fraction: []const u8,
    /// `text` is not the value's digits but the shortest decimal near
    /// enough to it that this could not tell the two apart, and begins
    /// `≈ `. What an expression that is exactly a short decimal, and was
    /// not seen to be, comes out as: `sin(1)^2 + cos(1)^2` is `≈ 1`.
    approx: bool = false,
    /// The value in a short exact form, when it is not a fraction but a
    /// fraction times π, a root, a power of e or a logarithm: `2√2`,
    /// `3π/4`, `e^3`; else empty.
    exact: []const u8 = "",
};

/// A whole number in decimal.
fn dec(a: Allocator, v: Int) Error![]const u8 {
    return v.toString(a, 10, .lower) catch |err| switch (err) {
        error.OutOfMemory => Error.OutOfMemory,
        else => unreachable, // base 10 is a base
    };
}

/// The value written in decimal, to at most `figures` significant
/// digits (at least 4).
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

/// `floor(|d| × 10^j)`.
fn tenScaled(a: Allocator, d: Dy, j: i64) Error!Int {
    var num = try d.m.cloneWithDifferentAllocator(a);
    num.abs();
    var den = try Int.initSet(a, 1);
    if (d.e >= 0) try num.shiftLeft(&num, @intCast(d.e)) else try den.shiftLeft(&den, @intCast(-d.e));
    const ten = try Int.initSet(a, 10);
    var p = try Int.init(a);
    try p.pow(&ten, @intCast(@abs(j)));
    var t = try Int.init(a);
    if (j >= 0) {
        try t.mul(&num, &p);
        num = t;
    } else {
        try t.mul(&den, &p);
        den = t;
    }
    var q = try Int.init(a);
    var r = try Int.init(a);
    try q.divFloor(&r, &num, &den);
    return q;
}

/// The place of the first significant digit of |d| (not zero):
/// 10^E <= |d| < 10^(E+1).
fn tenPlace(a: Allocator, d: Dy) Error!i64 {
    // |d| is in [2^(t-1), 2^t); log10 2 is a little over 0.30103.
    const t = d.top();
    var e: i64 = @divFloor((t - 1) * 30103, 100000);
    while (true) {
        const f = try tenScaled(a, d, -e);
        if (f.eqlZero()) {
            e -= 1;
        } else if (f.toConst().orderAgainstScalar(10) != .lt) {
            e += 1;
        } else return e;
    }
}

/// The first `k` digits of |d| (not zero), cut, and where they begin.
fn leadDigits(a: Allocator, d: Dy, k: usize) Error!struct { digits: []const u8, e: i64 } {
    const e = try tenPlace(a, d);
    const g = try tenScaled(a, d, @as(i64, @intCast(k)) - 1 - e);
    return .{ .digits = try dec(a, g), .e = e };
}

/// `m × 2^e` as a fraction.
fn dyNum(a: Allocator, d: Dy) Error!Num {
    if (d.e >= 0) {
        var m = try Int.init(a);
        try m.shiftLeft(&d.m, @intCast(d.e));
        return .{ .n = m, .d = try Int.initSet(a, 1) };
    }
    var den = try Int.initSet(a, 1);
    try den.shiftLeft(&den, @intCast(-d.e));
    return reduced(a, try d.m.cloneWithDifferentAllocator(a), den);
}

/// The place of the first digit of `x`, above zero: 10^E <= x < 10^(E+1).
fn numPlace(a: Allocator, x: Num) Error!i64 {
    // From the lengths of n and d, then put right by comparing.
    var e: i64 = @as(i64, @intCast((try dec(a, x.n)).len)) - @as(i64, @intCast((try dec(a, x.d)).len));
    while (true) {
        const p = try pow(a, try Num.fromInt(a, 10), try Num.fromInt(a, e));
        if (try order(a, x, p) == .lt) {
            e -= 1;
            continue;
        }
        const p1 = try mul(a, p, try Num.fromInt(a, 10));
        if (try order(a, x, p1) != .lt) {
            e += 1;
            continue;
        }
        return e;
    }
}

/// A short decimal `c` (above zero, at most `n` figures) times
/// `10^shift`, written `d.ddd e±E` after `≈ `: the ≈ answer of a value
/// too large or small to have been written whole.
fn approxScaled(a: Allocator, negative: bool, c: Num, n: usize, shift: i64) Error![]const u8 {
    var e = try numPlace(a, c);
    const ten = try Int.initSet(a, 10);
    const j: i64 = @as(i64, @intCast(n)) - 1 - e;
    var s = try Int.init(a);
    try s.pow(&ten, @intCast(@abs(j)));
    var g = try Int.init(a);
    var r = try Int.init(a);
    if (j >= 0) {
        var t = try Int.init(a);
        try t.mul(&c.n, &s);
        try g.divFloor(&r, &t, &c.d);
    } else {
        var t = try Int.init(a);
        try t.mul(&c.d, &s);
        try g.divFloor(&r, &c.n, &t);
    }
    var digits = try dec(a, g);
    if (digits.len > n) e += 1; // rounded up to the next power of ten
    var len = digits.len;
    while (len > 1 and digits[len - 1] == '0') len -= 1;
    digits = digits[0..len];
    const place = e + shift;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "\u{2248} ");
    if (negative) try out.append(a, '-');
    try out.append(a, digits[0]);
    if (digits.len > 1) {
        try out.append(a, '.');
        try out.appendSlice(a, digits[1..]);
    }
    try out.print(a, "e{s}{d}", .{ if (place < 0) "-" else "+", @abs(place) });
    return out.items;
}

/// The least decimal of `n` significant figures (at `x`'s place) that
/// is at least `x`, `x` above zero.
fn decimalAbove(a: Allocator, x: Num, n: usize) Error!Num {
    const ten = try Int.initSet(a, 10);
    const e = try numPlace(a, x);
    // ceil(x × 10^j) / 10^j.
    const j: i64 = @as(i64, @intCast(n)) - 1 - e;
    var s = try Int.init(a);
    try s.pow(&ten, @intCast(@abs(j)));
    var num = try Int.init(a);
    var den = try Int.init(a);
    if (j >= 0) {
        try num.mul(&x.n, &s);
        den = try x.d.cloneWithDifferentAllocator(a);
    } else {
        num = try x.n.cloneWithDifferentAllocator(a);
        try den.mul(&x.d, &s);
    }
    var q = try Int.init(a);
    var r = try Int.init(a);
    try q.divFloor(&r, &num, &den);
    if (!r.eqlZero()) try q.addScalar(&q, 1);
    if (j >= 0) return reduced(a, q, s);
    var t = try Int.init(a);
    try t.mul(&q, &s);
    return reduced(a, t, try Int.initSet(a, 1));
}

/// Digits of a value, cut and followed by `…`, laid out as `write` lays
/// out a cut fraction.
fn layout(a: Allocator, negative: bool, digits: []const u8, e: i64, figures: usize) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (negative) try out.append(a, '-');
    if (e >= -9 and e < @as(i64, @intCast(figures))) {
        if (e < 0) {
            try out.appendSlice(a, "0.");
            try out.appendNTimes(a, '0', @intCast(-e - 1));
            try out.appendSlice(a, digits);
        } else {
            const int_len: usize = @intCast(e + 1);
            try out.appendSlice(a, digits[0..int_len]);
            if (int_len < digits.len) {
                try out.append(a, '.');
                try out.appendSlice(a, digits[int_len..]);
            }
        }
        try out.appendSlice(a, "\u{2026}");
    } else {
        try out.append(a, digits[0]);
        try out.append(a, '.');
        try out.appendSlice(a, digits[1..]);
        try out.appendSlice(a, "\u{2026}");
        try out.print(a, "e{s}{d}", .{ if (e < 0) "-" else "+", @abs(e) });
    }
    return out.items;
}

/// A value that is not a fraction, in a short exact form, or "".
fn exactForm(a: Allocator, v: Val) Error![]const u8 {
    // Nothing long is worth writing out, or worth the time to.
    if (v.q.n.bitCountAbs() > 100 or v.q.d.bitCountAbs() > 100) return "";
    switch (v.irr) {
        .sqrt => |n| if (n.bitCountAbs() > 100) return "",
        .exp, .ln => |r| if (r.n.bitCountAbs() > 100 or r.d.bitCountAbs() > 100) return "",
        else => {},
    }
    var out: std.ArrayList(u8) = .empty;
    const n = v.q.n;
    var mag = try n.cloneWithDifferentAllocator(a);
    mag.abs();
    const unit = mag.toConst().orderAgainstScalar(1) == .eq;
    if (v.q.negative()) try out.append(a, '-');
    switch (v.irr) {
        .one, .tree => return "",
        .pi, .sqrt => {
            if (!unit) try out.appendSlice(a, try dec(a, mag));
            if (v.irr == .pi) try out.appendSlice(a, "\u{03c0}") else {
                try out.appendSlice(a, "\u{221a}");
                try out.appendSlice(a, try dec(a, v.irr.sqrt));
            }
        },
        .exp, .ln => {
            if (!unit) {
                try out.appendSlice(a, try dec(a, mag));
                try out.appendSlice(a, "\u{00b7}");
            }
            if (v.irr == .exp) {
                const r = v.irr.exp;
                try out.append(a, 'e');
                if (!r.isOne()) {
                    try out.append(a, '^');
                    if (r.isWhole()) try out.appendSlice(a, try dec(a, r.n)) else try out.print(a, "({s}/{s})", .{ try dec(a, r.n), try dec(a, r.d) });
                }
            } else {
                const r = v.irr.ln;
                try out.appendSlice(a, "ln(");
                try out.appendSlice(a, try dec(a, r.n));
                if (!r.isWhole()) {
                    try out.append(a, '/');
                    try out.appendSlice(a, try dec(a, r.d));
                }
                try out.append(a, ')');
            }
        },
    }
    if (!v.q.isWhole()) {
        try out.append(a, '/');
        try out.appendSlice(a, try dec(a, v.q.d));
    }
    if (out.items.len > 40) return "";
    return out.items;
}

/// A value that is not a fraction, written: its digits as far as they
/// are certain, cut; or, when they are never certain, the nearest short
/// decimal marked `≈`.
fn writeIrrational(a: Allocator, v: Val, figures_in: usize) Error!Written {
    const figures = @max(figures_in, 4);
    const node = try toNode(a, v);
    const b = bitsFor(figures);
    var ev: Ev = .{ .a = a, .p = b.first };
    const exact = try exactForm(a, v);
    var last: ?Iv = null;
    // The last interval with both ends on one side of zero, as y × 10^shift.
    var scaled: ?struct { y: Iv, shift: i64 } = null;
    while (true) {
        if (ev.node(node)) |x| {
            last = x;
            scaled = null;
            if (x.lo.isZero() and x.hi.isZero()) return .{ .text = "0", .whole = true, .fraction = "" };
            if (x.lo.sign() == x.hi.sign() and x.lo.sign() != 0) {
                if (ev.decScaled(x)) |sc| {
                    scaled = .{ .y = sc.y, .shift = sc.shift };
                    // Every value in between begins with the digits both
                    // ends begin with: cutting is monotone.
                    const l = try leadDigits(a, sc.y.lo, figures);
                    const h = try leadDigits(a, sc.y.hi, figures);
                    if (l.e == h.e and std.mem.eql(u8, l.digits, h.digits)) {
                        return .{ .text = try layout(a, x.lo.sign() < 0, l.digits, l.e + sc.shift, figures), .whole = false, .fraction = "", .exact = exact };
                    }
                } else |err| switch (err) {
                    error.NeedPrecision => {},
                    else => |e| return e,
                }
            }
        } else |err| switch (err) {
            error.NeedPrecision => {
                if (ev.p >= b.cap) return Error.Undecidable;
                ev.p = @min(2 * ev.p, b.cap);
                continue;
            },
            else => |e| return e,
        }
        if (ev.p >= b.cap) break;
        ev.p = @min(2 * ev.p, b.cap);
    }
    // As many bits as this will use, and the two ends still differ in a
    // digit: the value is on a digit's edge, or is zero. The shortest
    // decimal both ends round to, marked as not the value's digits.
    const x = last.?;
    if (x.lo.sign() != x.hi.sign() or x.lo.isZero() or x.hi.isZero()) {
        // Zero is between them. If both are this near it, say ≈ 0.
        const near: i64 = -@as(i64, @intCast(b.cap / 2));
        if ((x.lo.isZero() or x.lo.top() < near) and (x.hi.isZero() or x.hi.top() < near))
            return .{ .text = "\u{2248} 0", .whole = false, .fraction = "", .approx = true, .exact = exact };
        // Not one digit with all the bits this will use: a step on the
        // way is too large for them (e^10000 + 1 - e^10000).
        return Error.TooLarge;
    }
    const negative = x.hi.sign() < 0;
    // Both ends on one side of zero were scaled at the last try.
    const sc = scaled orelse return Error.TooLarge;
    var lo = try dyNum(a, sc.y.lo);
    var hi = try dyNum(a, sc.y.hi);
    if (negative) {
        const t = try neg(a, hi);
        hi = try neg(a, lo);
        lo = t;
    }
    var n: usize = 1;
    while (n <= figures) : (n += 1) {
        // The least decimal of n figures that is at least lo.
        const c = try decimalAbove(a, lo, n);
        if (try order(a, c, hi) != .gt) {
            if (sc.shift != 0) return .{ .text = try approxScaled(a, negative, c, n, sc.shift), .whole = false, .fraction = "", .approx = true, .exact = exact };
            const w = try write(a, if (negative) try neg(a, c) else c, figures);
            const text = try std.mem.concat(a, u8, &.{ "\u{2248} ", w.text });
            return .{ .text = text, .whole = false, .fraction = "", .approx = true, .exact = exact };
        }
    }
    return Error.TooLarge;
}

/// A value written: a fraction exactly as `write` has it, anything
/// else by `writeIrrational`.
pub fn writeVal(a: Allocator, v: Val, figures: usize) Error!Written {
    if (v.irr == .one) return write(a, v.q, figures);
    return writeIrrational(a, v, figures);
}

/// An expression's value, written. The one call a calculator makes.
pub fn calculate(a: Allocator, src: []const u8, figures: usize, at: ?*usize) Error!Written {
    return writeVal(a, try eval(a, src, at), figures);
}

// ------------------------------------------------------- kept values
//
// A script keeps a value from one line to the next and copies it about
// as it likes: into a list, out of a function, into a name that lives
// for the session. A value of big numbers and pointers would have to be
// followed everywhere it went. So a value a script holds is kept flat:
// a run of bytes (`flatten`) that `unflatten` makes into a value again.
// It holds no pointer, so copying it is copying bytes. A fraction is
// kept in lowest terms, so one fraction is always the same bytes.

/// The most bytes a kept value may take: two fractions of `max_bits`
/// each fit with room to spare.
pub const max_flat = 256 << 10;
/// The most steps the expression of a kept value may have, each counted
/// every time it is reached: `x * x` of an expression is twice its
/// steps, so squaring one again and again is refused here and not left
/// to grow without bound.
pub const max_flat_nodes = 2000;

const Limb = std.math.big.Limb;

const Flat = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    nodes: usize = 0,

    fn bytes(f: *Flat, s: []const u8) Error!void {
        if (f.out.items.len + s.len > max_flat) return Error.TooLarge;
        try f.out.appendSlice(f.a, s);
    }

    fn byte(f: *Flat, b: u8) Error!void {
        try f.bytes(&.{b});
    }

    fn int(f: *Flat, x: *const Int) Error!void {
        const c = x.toConst();
        try f.byte(if (c.positive) 0 else 1);
        const n: u32 = @intCast(c.limbs.len);
        try f.bytes(std.mem.asBytes(&n));
        try f.bytes(std.mem.sliceAsBytes(c.limbs));
    }

    fn num(f: *Flat, x: Num) Error!void {
        try f.int(&x.n);
        try f.int(&x.d);
    }

    fn val(f: *Flat, v: Val) Error!void {
        try f.num(v.q);
        try f.byte(@intFromEnum(std.meta.activeTag(v.irr)));
        switch (v.irr) {
            .one, .pi => {},
            .sqrt => |n| try f.int(&n),
            .exp, .ln => |r| try f.num(r),
            .tree => |t| try f.node(t),
        }
    }

    fn node(f: *Flat, n: *const Node) Error!void {
        f.nodes += 1;
        if (f.nodes > max_flat_nodes) return Error.TooLarge;
        try f.byte(@intFromEnum(std.meta.activeTag(n.op)));
        switch (n.op) {
            .leaf => |v| try f.val(v),
            .add, .mul, .div => |k| {
                try f.node(k[0]);
                try f.node(k[1]);
            },
            .powi => |p| {
                try f.bytes(std.mem.asBytes(&p.n));
                try f.node(p.x);
            },
            .powq => |p| {
                try f.num(p.y);
                try f.node(p.x);
            },
            .func => |fx| {
                try f.byte(@intFromEnum(fx.f));
                try f.node(fx.x);
            },
        }
    }
};

/// `v` as bytes that hold no pointer, for keeping (see above).
/// `Error.TooLarge` past `max_flat` bytes or `max_flat_nodes` steps.
pub fn flatten(a: Allocator, v: Val) Error![]const u8 {
    var f: Flat = .{ .a = a };
    try f.val(v);
    return f.out.items;
}

const Unflat = struct {
    a: Allocator,
    src: []const u8,
    at: usize = 0,

    fn take(u: *Unflat, n: usize) Error![]const u8 {
        if (n > u.src.len - u.at) return Error.Syntax;
        defer u.at += n;
        return u.src[u.at..][0..n];
    }

    fn byte(u: *Unflat) Error!u8 {
        return (try u.take(1))[0];
    }

    fn int(u: *Unflat) Error!Int {
        const positive = try u.byte() == 0;
        const n = std.mem.bytesToValue(u32, try u.take(4));
        if (n == 0) return Error.Syntax;
        const raw = try u.take(@as(usize, n) * @sizeOf(Limb));
        const limbs = try u.a.alloc(Limb, n);
        @memcpy(std.mem.sliceAsBytes(limbs), raw);
        const c: std.math.big.int.Const = .{ .limbs = limbs, .positive = positive };
        return c.toManaged(u.a);
    }

    fn num(u: *Unflat) Error!Num {
        const n = try u.int();
        return .{ .n = n, .d = try u.int() };
    }

    fn val(u: *Unflat) Error!Val {
        const q = try u.num();
        const tag = std.enums.fromInt(std.meta.Tag(Irr), try u.byte()) orelse return Error.Syntax;
        return .{ .q = q, .irr = switch (tag) {
            .one => .one,
            .pi => .pi,
            .sqrt => .{ .sqrt = try u.int() },
            .exp => .{ .exp = try u.num() },
            .ln => .{ .ln = try u.num() },
            .tree => .{ .tree = try u.node() },
        } };
    }

    fn node(u: *Unflat) Error!*const Node {
        const Tag = std.meta.Tag(@FieldType(Node, "op"));
        const tag = std.enums.fromInt(Tag, try u.byte()) orelse return Error.Syntax;
        return mkNode(u.a, switch (tag) {
            .leaf => .{ .leaf = try u.val() },
            .add => .{ .add = .{ try u.node(), try u.node() } },
            .mul => .{ .mul = .{ try u.node(), try u.node() } },
            .div => .{ .div = .{ try u.node(), try u.node() } },
            .powi => blk: {
                const n = std.mem.bytesToValue(i64, try u.take(8));
                break :blk .{ .powi = .{ .n = n, .x = try u.node() } };
            },
            .powq => blk: {
                const y = try u.num();
                break :blk .{ .powq = .{ .y = y, .x = try u.node() } };
            },
            .func => blk: {
                const f = std.enums.fromInt(Func, try u.byte()) orelse return Error.Syntax;
                break :blk .{ .func = .{ .f = f, .x = try u.node() } };
            },
        });
    }
};

/// The value `flatten` kept. Its parts are made in `a`.
pub fn unflatten(a: Allocator, bytes: []const u8) Error!Val {
    var u: Unflat = .{ .a = a, .src = bytes };
    const v = try u.val();
    if (u.at != bytes.len) return Error.Syntax;
    return v;
}

/// The whole number a kept value is, when it is one that fits an i64;
/// read from the bytes, with nothing made.
pub fn flatInt(bytes: []const u8) ?i64 {
    const L = @sizeOf(Limb);
    // n: a sign, a count, the limbs; d: the same; then the kind.
    if (bytes.len < 5) return null;
    const nl = std.mem.bytesToValue(u32, bytes[1..5]);
    if (nl != 1 or L > 8) return null;
    const d_at = 5 + L;
    if (bytes.len != d_at + 5 + L + 1) return null;
    if (bytes[d_at] != 0 or std.mem.bytesToValue(u32, bytes[d_at + 1 ..][0..4]) != 1) return null;
    if (std.mem.bytesToValue(Limb, bytes[d_at + 5 ..][0..L]) != 1) return null;
    if (bytes[bytes.len - 1] != @intFromEnum(std.meta.Tag(Irr).one)) return null;
    const m: u64 = std.mem.bytesToValue(Limb, bytes[5..][0..L]);
    if (bytes[0] == 0) return std.math.cast(i64, m);
    if (m == @as(u64, 1) << 63) return std.math.minInt(i64);
    return -(std.math.cast(i64, m) orelse return null);
}

/// `v` written as a sum `eval` reads back to the same value: `1/3`,
/// `(3/4)*pi`, `sqrt(2)`, `((1) + (sqrt(3)))`. Not for reading: it is
/// the form a value is saved in as text.
pub fn source(a: Allocator, v: Val) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try srcVal(a, &out, v);
    return out.items;
}

fn srcNum(a: Allocator, out: *std.ArrayList(u8), x: Num) Error!void {
    try out.appendSlice(a, try dec(a, x.n));
    if (!x.isWhole()) {
        try out.append(a, '/');
        try out.appendSlice(a, try dec(a, x.d));
    }
}

fn srcVal(a: Allocator, out: *std.ArrayList(u8), v: Val) Error!void {
    if (v.irr == .one) return srcNum(a, out, v.q);
    if (!v.q.isOne()) {
        try out.append(a, '(');
        try srcNum(a, out, v.q);
        try out.appendSlice(a, ")*");
    }
    switch (v.irr) {
        .one => unreachable,
        .pi => try out.appendSlice(a, "pi"),
        .sqrt => |n| try out.print(a, "sqrt({s})", .{try dec(a, n)}),
        .exp, .ln => |r| {
            try out.appendSlice(a, if (v.irr == .exp) "exp(" else "ln(");
            try srcNum(a, out, r);
            try out.append(a, ')');
        },
        .tree => |t| try srcNode(a, out, t),
    }
}

fn srcNode(a: Allocator, out: *std.ArrayList(u8), n: *const Node) Error!void {
    switch (n.op) {
        .leaf => |v| {
            try out.append(a, '(');
            try srcVal(a, out, v);
            try out.append(a, ')');
        },
        .add, .mul, .div => |k| {
            try out.append(a, '(');
            try srcNode(a, out, k[0]);
            try out.appendSlice(a, switch (n.op) {
                .add => " + ",
                .mul => " * ",
                else => " / ",
            });
            try srcNode(a, out, k[1]);
            try out.append(a, ')');
        },
        .powi => |p| {
            try out.append(a, '(');
            try srcNode(a, out, p.x);
            try out.print(a, ")^({d})", .{p.n});
        },
        .powq => |p| {
            try out.append(a, '(');
            try srcNode(a, out, p.x);
            try out.appendSlice(a, ")^(");
            try srcNum(a, out, p.y);
            try out.append(a, ')');
        },
        .func => |f| {
            try out.appendSlice(a, @tagName(f.f));
            try out.append(a, '(');
            try srcNode(a, out, f.x);
            try out.append(a, ')');
        },
    }
}

/// A whole number, as a value.
pub fn fromInt(a: Allocator, i: i64) Error!Val {
    return rational(try Num.fromInt(a, i));
}

/// A function of a value: `sqrt`, `sin`, ... as the calculator has it.
pub fn func(a: Allocator, f: Func, x: Val) Error!Val {
    return apply(a, f, x);
}

/// Whether `v` has a value that can be worked out at all: a tree is
/// worked out once as an interval, with more bits until no step on the
/// way needs to know more than it can (a division by a value that
/// cannot be told from zero never can: `1/(sin(1)^2 + cos(1)^2 - 1)`
/// is `Error.Undecidable`). `calc` finds that out when it writes an
/// answer; a value a script keeps is checked when it is made, so that
/// a value is never kept that nothing can use. A value that is zero and
/// not seen to be (`sin(1)^2 + cos(1)^2 - 1`) passes: its interval is
/// there, about zero.
pub fn check(a: Allocator, v: Val) Error!void {
    if (v.irr != .tree) return;
    const b = bitsFor(20);
    var ev: Ev = .{ .a = a, .p = b.first };
    while (true) {
        if (ev.node(v.irr.tree)) |_| return else |err| switch (err) {
            error.NeedPrecision => {},
            else => |e| return e,
        }
        if (ev.p >= b.cap) return Error.Undecidable;
        ev.p = @min(2 * ev.p, b.cap);
    }
}

/// The sign of `v`: -1, 0 or 1. A value that is not seen to be zero
/// and cannot be told from it is `Error.Undecidable`, never a guess.
pub fn signVal(a: Allocator, v: Val) Error!i32 {
    return signOf(a, v);
}

/// `x` against `y`. Fractions, and values of one kind (`π/2` and `π`),
/// are compared exactly; anything else by the sign of the difference,
/// worked out as an interval with more bits until it is on one side of
/// zero. Two values that are equal and not seen to be (`sin(1)^2 +
/// cos(1)^2` and `1`) are `Error.Undecidable`.
pub fn compare(a: Allocator, x: Val, y: Val) Error!std.math.Order {
    if (x.irr == .one and y.irr == .one) return order(a, x.q, y.q);
    const s = try signOf(a, try vSub(a, x, y));
    return std.math.order(s, 0);
}

/// Which whole number a value is taken to: `floor` the one at most it,
/// `ceil` the one at least it, `trunc` toward zero, `round` the nearest
/// with a half away from zero (as `2.5` is `3`).
pub const Rounding = enum { floor, ceil, trunc, round };

fn wholeNum(a: Allocator, x: Num, r: Rounding) Error!Int {
    var q = try Int.init(a);
    var rem = try Int.init(a);
    switch (r) {
        .floor => try q.divFloor(&rem, &x.n, &x.d),
        .trunc => try q.divTrunc(&rem, &x.n, &x.d),
        .ceil => {
            var n = try x.n.cloneWithDifferentAllocator(a);
            n.negate();
            try q.divFloor(&rem, &n, &x.d);
            q.negate();
        },
        .round => {
            // sign × floor(|x| + 1/2) = sign × floor((2|n| + d) / 2d).
            var n = try x.n.cloneWithDifferentAllocator(a);
            n.abs();
            try n.shiftLeft(&n, 1);
            try n.add(&n, &x.d);
            var d2 = try Int.init(a);
            try d2.shiftLeft(&x.d, 1);
            try q.divFloor(&rem, &n, &d2);
            if (x.negative()) q.negate();
        },
    }
    return q;
}

/// `wholeNum` of an interval's end, which may be far too small to be
/// worth making into a fraction.
fn dyWhole(a: Allocator, d: Dy, r: Rounding) Error!Int {
    if (d.isZero()) return Int.initSet(a, 0);
    if (d.top() > max_bits) return Error.TooLarge;
    if (d.top() < -2) {
        // Under a quarter in size.
        const pos = d.sign() > 0;
        return Int.initSet(a, @as(i64, switch (r) {
            .floor => if (pos) 0 else -1,
            .ceil => if (pos) 1 else 0,
            .trunc, .round => 0,
        }));
    }
    return wholeNum(a, try dyNum(a, d), r);
}

/// `v` taken to a whole number. A value that is not a fraction is
/// worked out until both ends of its interval go to the same whole
/// number; one exactly on the edge (a whole number for `floor`, a half
/// for `round`) that was not seen to be is `Error.Undecidable`.
pub fn toWhole(a: Allocator, v: Val, r: Rounding) Error!Val {
    if (v.irr == .one) return rational(.{ .n = try wholeNum(a, v.q, r), .d = try Int.initSet(a, 1) });
    const n = try toNode(a, v);
    const b = bitsFor(20);
    var cap = b.cap;
    var ev: Ev = .{ .a = a, .p = b.first };
    while (true) {
        if (ev.node(n)) |x| {
            const lo = try dyWhole(a, x.lo, r);
            const hi = try dyWhole(a, x.hi, r);
            if (lo.order(hi) == .eq) return rational(.{ .n = lo, .d = try Int.initSet(a, 1) });
            // A large value needs as many bits as it has before its
            // last whole digit is known.
            const t = @max(x.lo.top(), x.hi.top());
            if (t > 0) cap = @max(cap, b.cap + @as(usize, @intCast(t)));
        } else |err| switch (err) {
            error.NeedPrecision => {},
            else => |e| return e,
        }
        if (ev.p >= cap) return Error.Undecidable;
        ev.p = @min(2 * ev.p, cap);
    }
}

/// The nearest double to a fraction (ties to even), or ±inf past the
/// largest.
fn numF64(a: Allocator, x: Num) Error!f64 {
    if (x.isZero()) return 0;
    var n = try x.n.cloneWithDifferentAllocator(a);
    n.abs();
    const bn: i64 = @intCast(n.bitCountAbs());
    const bd: i64 = @intCast(x.d.bitCountAbs());
    // n·2^k/d is then at least 2^52 and under 2^54; never past 2^-1074
    // for its last bit, the least a double has.
    var k: i64 = @min(53 - (bn - bd), 1074);
    var q = try Int.init(a);
    var rem = try Int.init(a);
    var bot = try Int.init(a);
    while (true) {
        var top = try n.cloneWithDifferentAllocator(a);
        try bot.copy(x.d.toConst());
        if (k >= 0) try top.shiftLeft(&top, @intCast(k)) else try bot.shiftLeft(&bot, @intCast(-k));
        try q.divFloor(&rem, &top, &bot);
        if (q.bitCountAbs() > 53) {
            k -= 1;
            continue;
        }
        break;
    }
    try rem.shiftLeft(&rem, 1);
    const half = rem.order(bot);
    if (half == .gt or (half == .eq and q.isOdd())) try q.addScalar(&q, 1);
    const m = q.toConst().toInt(u64) catch unreachable;
    if (-k > 2000) return if (x.negative()) -std.math.inf(f64) else std.math.inf(f64);
    const f = std.math.ldexp(@as(f64, @floatFromInt(m)), @intCast(-k));
    return if (x.negative()) -f else f;
}

fn dyF64(a: Allocator, d: Dy) Error!f64 {
    if (d.isZero()) return 0;
    const s: f64 = @floatFromInt(d.sign());
    if (d.top() > 1100) return s * std.math.inf(f64);
    // Under half the least double: it is zero.
    if (d.top() < -1080) return s * 0.0;
    return numF64(a, try dyNum(a, d));
}

/// The double nearest `v` (ties to even). `Error.TooLarge` past the
/// largest double; `Error.Undecidable` for a value exactly half way
/// between two doubles that was not seen to be.
pub fn toFloat(a: Allocator, v: Val) Error!f64 {
    if (v.irr == .one) {
        const f = try numF64(a, v.q);
        if (std.math.isInf(f)) return Error.TooLarge;
        return f;
    }
    const n = try toNode(a, v);
    const b = bitsFor(20);
    var ev: Ev = .{ .a = a, .p = b.first };
    while (true) {
        if (ev.node(n)) |x| {
            const lo = try dyF64(a, x.lo);
            const hi = try dyF64(a, x.hi);
            if (lo == hi) {
                if (std.math.isInf(lo)) return Error.TooLarge;
                return lo;
            }
        } else |err| switch (err) {
            error.NeedPrecision => {},
            else => |e| return e,
        }
        if (ev.p >= b.cap) return Error.Undecidable;
        ev.p = @min(2 * ev.p, b.cap);
    }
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
    // An exponent past an i64 is refused at once; 9^9^9 is not (it is
    // worked out in digits).
    try testing.expectError(Error.TooLarge, eval(a, "2^(2^70)", null));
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

test "calc: ans is the last answer, exactly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Before there is an answer, a sum that says `ans` is refused, and
    // says why: it is not a syntax error.
    try testing.expectError(Error.NoAnswer, evalWith(a, "ans*2", null, null));
    try testing.expectError(Error.NoAnswer, eval(a, "ans", null));
    // A third, carried as a third: times 3 it is 1, which its digits
    // (0.3333333333) times 3 would not be.
    const third = try eval(a, "1/3", null);
    const one = try evalWith(a, "ans*3", third, null);
    try testing.expect(one.isRational());
    try testing.expect(one.q.isOne());
    try testing.expectEqualStrings("1", (try writeVal(a, try evalWith(a, "ans\u{00d7}3", third, null), 30)).text);
    // Anywhere in a sum, more than once, and inside a function.
    try testing.expectEqualStrings("2/3", (try writeVal(a, try evalWith(a, "ans + ans", third, null), 30)).fraction);
    try testing.expectEqualStrings("4", (try writeVal(a, try evalWith(a, "sqrt(ans)*sqrt(ans)", try eval(a, "4", null), null), 30)).text);
    // An irrational answer stays exact: √2 carried and squared is 2.
    const root2 = try eval(a, "sqrt(2)", null);
    try testing.expectEqualStrings("2", (try writeVal(a, try evalWith(a, "ans^2", root2, null), 30)).text);
    // A sum that fails leaves nothing to carry: the caller keeps the
    // answer it had (the Calculator does), and the next sum still sees it.
    try testing.expectError(Error.DivideByZero, evalWith(a, "ans/0", third, null));
    try testing.expectEqualStrings("1", (try writeVal(a, try evalWith(a, "3*ans", third, null), 30)).text);
    // `ans` is a value: a number may not be put beside it.
    try testing.expectError(Error.Syntax, evalWith(a, "2ans", third, null));
    // The degree sign has a typed name too.
    try testing.expectEqualStrings("1/2", (try writeVal(a, try eval(a, "sin(30deg)", null), 30)).fraction);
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
            try testing.expect(v.isRational());
            const got = try std.fmt.allocPrint(a, "{s}/{s}", .{ try v.q.n.toString(a, 10, .lower), try v.q.d.toString(a, 10, .lower) });
            if (!std.mem.eql(u8, got, want)) {
                std.debug.print("calc: {s} is {s}, not {s}\n", .{ src, want, got });
                return error.WrongAnswer;
            }
            // And what is written is the value: read back, when it is
            // the whole of it and has no mark in it, it is the same.
            const w = try write(a, v.q, 60);
            if (w.whole and std.mem.indexOfScalar(u8, w.text, '(') == null) {
                const back = try eval(a, w.text, null);
                if (!back.q.eql(v.q)) {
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
        const v = (try eval(a, src, null)).q;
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

fn expectExact(src: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = eval(a, src, null) catch |err| {
        std.debug.print("calc: {s} failed with {t}\n", .{ src, err });
        return err;
    };
    if (!v.isRational()) {
        std.debug.print("calc: {s} was not found to be a fraction\n", .{src});
        return error.NotExact;
    }
    const w = try writeVal(a, v, 20);
    try testing.expectEqualStrings(want, w.text);
    try testing.expect(w.whole and !w.approx);
}

test "calc: roots, logarithms and angles that are fractions come out as fractions" {
    try expectExact("\u{221a}2*\u{221a}2", "2");
    try expectExact("\u{221a}2*\u{221a}8", "4");
    try expectExact("(\u{221a}2)^2", "2");
    try expectExact("\u{221a}2^2", "2");
    try expectExact("sqrt(18)/sqrt(2)", "3");
    try expectExact("1/\u{221a}2*\u{221a}2", "1");
    try expectExact("\u{221a}2*\u{221a}3 \u{2212} \u{221a}6", "0");
    try expectExact("\u{221a}(1/4)", "0.5");
    try expectExact("sqrt 16", "4");
    try expectExact("-\u{221a}4", "-2");
    try expectExact("sin(pi/6)", "0.5");
    try expectExact("sin(30\u{00b0})", "0.5");
    try expectExact("sin 30\u{00b0}", "0.5");
    try expectExact("sin(390\u{00b0})", "0.5");
    try expectExact("cos(-60\u{00b0})", "0.5");
    try expectExact("cos(pi/3)", "0.5");
    try expectExact("tan(pi/4)", "1");
    try expectExact("sin(pi)", "0");
    try expectExact("cos(\u{03c0})", "-1");
    try expectExact("sin(7*pi/6)", "-0.5");
    try expectExact("sin(-pi/6)", "-0.5");
    try expectExact("sin(pi/4)^2", "0.5");
    try expectExact("cos(5*pi/4)*\u{221a}2", "-1");
    try expectExact("tan(pi/3)^2", "3");
    try expectExact("tan(2*pi/3)^2", "3");
    try expectExact("tan(pi/6)*\u{221a}3", "1");
    try expectExact("asin(1/2)*6/pi", "1");
    try expectExact("acos(-1)/pi", "1");
    try expectExact("acos(1)", "0");
    try expectExact("atan(\u{221a}3)*3/pi", "1");
    try expectExact("atan(1)*4 \u{2212} pi", "0");
    try expectExact("2*\u{03c0} + 3*\u{03c0} \u{2212} 5*\u{03c0}", "0");
    try expectExact("ln(e)", "1");
    try expectExact("ln(e^5)", "5");
    try expectExact("ln 1", "0");
    try expectExact("e^(ln 5)", "5");
    try expectExact("exp(ln(7)/3)^3", "7");
    try expectExact("(2^(1/3))^3", "2");
    try expectExact("2^(1/3)*2^(2/3)", "2");
    try expectExact("4^(1/3)/2^(2/3)", "1");
    try expectExact("ln(2^(1/3))*3/ln(2)", "1");
    try expectExact("e^0", "1");
    try expectExact("e^2*e^-2", "1");
    try expectExact("exp(3)/e^3", "1");
    try expectExact("(e^2)^(1/2)/e", "1");
    try expectExact("log(1000)", "3");
    try expectExact("log 0.01", "-2");
    try expectExact("log(\u{221a}10)", "0.5");
    try expectExact("ln(8)/ln(2)", "3");
    try expectExact("ln(1/4)/ln(2)", "-2");
    try expectExact("4^(1/2)", "2");
    try expectExact("8^(1/3)", "2");
    try expectExact("(-8)^(1/3)", "-2");
    try expectExact("(-8)^(2/3)", "4");
    try expectExact("27^(2/3)", "9");
    try expectExact("16^0.25", "2");
    try expectExact("(4/9)^(-1/2)", "1.5");
    try expectExact("(1/3)^(1/2)*\u{221a}3", "1");
    try expectExact("abs(-3)", "3");
    try expectExact("abs(-\u{221a}2)^2", "2");
    try expectExact("sin(1) - sin(1)", "0");
    try expectExact("tan(atan(3.7))", "3.7");
    try expectExact("0^pi", "0");
}

test "calc: an exact form beside the digits" {
    const cases = [_][2][]const u8{
        .{ "\u{221a}8", "2\u{221a}2" },    .{ "3*pi/4", "3\u{03c0}/4" },   .{ "-pi/2", "-\u{03c0}/2" },
        .{ "1/\u{221a}2", "\u{221a}2/2" }, .{ "e^3", "e^3" },              .{ "e^(1/2)", "e^(1/2)" },
        .{ "2*e", "2\u{00b7}e" },          .{ "ln(8)", "3\u{00b7}ln(2)" }, .{ "asin(\u{221a}3/2)", "\u{03c0}/3" },
        .{ "exp(-1000)", "e^-1000" },      .{ "ln(1/2)", "-ln(2)" },       .{ "2^0.5", "\u{221a}2" },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const w = try calculate(arena.allocator(), c[0], 20, null);
        try testing.expectEqualStrings(c[1], w.exact);
        try testing.expect(!w.whole and !w.approx and w.fraction.len == 0);
    }
    // Nothing for a fraction (it has `fraction`) or a tree.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("", (try calculate(arena.allocator(), "1/3", 20, null)).exact);
    try testing.expectEqualStrings("", (try calculate(arena.allocator(), "sin 1", 20, null)).exact);
}

test "calc: the names, the root sign and the degree sign" {
    try expectCalc("2e3", "2000");
    try expectCalc("e", "2.7182818284590452353\u{2026}");
    try expectCalc("e x 2", "5.4365636569180904707\u{2026}");
    try expectCalc("\u{03c0}", "3.1415926535897932384\u{2026}");
    try expectCalc("2^-0.5", "0.70710678118654752440\u{2026}");
    try expectCalc("-pi", "-3.1415926535897932384\u{2026}");
    try expectCalc("pi*1e30", "3.1415926535897932384\u{2026}e+30");
    try expectCalc("pi/1e30", "3.1415926535897932384\u{2026}e-30");
    try expectCalc("exp(-10)", "0.000045399929762484851535\u{2026}");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var at: usize = 0;
    // No multiplying by putting side by side.
    try testing.expectError(Error.Syntax, eval(a, "2\u{03c0}", &at));
    try testing.expectEqual(@as(usize, 1), at);
    try testing.expectError(Error.Syntax, eval(a, "2e", null));
    try testing.expectError(Error.Syntax, eval(a, "e3", &at));
    try testing.expectEqual(@as(usize, 1), at);
    try testing.expectError(Error.Syntax, eval(a, "sin", null));
    try testing.expectError(Error.Syntax, eval(a, "sin()", null));
    try testing.expectError(Error.Syntax, eval(a, "\u{221a}", null));
    try testing.expectError(Error.Syntax, eval(a, "foo(2)", &at));
    try testing.expectEqual(@as(usize, 0), at);
    try testing.expectError(Error.Syntax, eval(a, "sqrt(2", null));
}

test "calc: what has no real value, or cannot be told from zero" {
    const cases = [_]struct { []const u8, Error }{
        .{ "\u{221a}(-1)", Error.NotReal },
        .{ "\u{221a}-4", Error.NotReal },
        .{ "ln(0)", Error.NotReal },
        .{ "ln(-1)", Error.NotReal },
        .{ "log(-pi)", Error.NotReal },
        .{ "asin(2)", Error.NotReal },
        .{ "acos(-1.5)", Error.NotReal },
        .{ "asin(\u{221a}2)", Error.NotReal },
        .{ "tan(pi/2)", Error.NotReal },
        .{ "tan(-90\u{00b0})", Error.NotReal },
        .{ "(-8)^(1/2)", Error.NotReal },
        .{ "(-2)^pi", Error.NotReal },
        .{ "(-pi)^(1/2)", Error.NotReal },
        // Trees: found out when they are worked.
        .{ "ln(sin(1) - 1)", Error.NotReal },
        .{ "\u{221a}(sin(1) - 1)", Error.NotReal },
        .{ "asin(sin(1) + 1)", Error.NotReal },
        .{ "(sin(1) - 1)^(1/4)", Error.NotReal },
        .{ "1/(\u{221a}2*\u{221a}2 \u{2212} 2)", Error.DivideByZero },
        .{ "1/(sin(pi))", Error.DivideByZero },
        .{ "0^(-pi)", Error.DivideByZero },
        .{ "1/(sin(1)^2+cos(1)^2\u{2212}1)", Error.Undecidable },
        .{ "\u{221a}(sin(1)^2+cos(1)^2\u{2212}1)", Error.Undecidable },
        .{ "ln(sin(1)^2+cos(1)^2\u{2212}1)", Error.Undecidable },
        .{ "exp(10^9)", Error.TooLarge },
        .{ "exp(-10^9)", Error.TooLarge },
        .{ "e^200000", Error.TooLarge },
        .{ "exp(10^5*pi)", Error.TooLarge },
        // Past 2^40 bits either way: 9^9^9 is not, its power is.
        .{ "9^9^9^9", Error.TooLarge },
        .{ "2^(2^41)", Error.TooLarge },
        .{ "pi^(10^12)", Error.TooLarge },
        .{ "pi^(-10^12)", Error.TooLarge },
        // Nearer zero than the bits a function would add for it.
        .{ "sin(2^(-10^7))", Error.TooLarge },
        .{ "sin(10^10000)", Error.TooLarge },
        // Not a digit of it with the bits allowed: 1 against 2^14427.
        .{ "exp(10000)+1-exp(10000)", Error.TooLarge },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        if (calculate(arena.allocator(), c[0], 40, null)) |w| {
            std.debug.print("calc: {s} came to {s}, not {t}\n", .{ c[0], w.text, c[1] });
            return error.NotRefused;
        } else |err| if (err != c[1]) {
            std.debug.print("calc: {s} was refused with {t}, not {t}\n", .{ c[0], err, c[1] });
            return error.WrongRefusal;
        }
    }
}

fn millisSince(t0: std.Io.Timestamp) i96 {
    return @divTrunc(t0.durationTo(std.Io.Timestamp.now(testing.io, .awake)).nanoseconds, std.time.ns_per_ms);
}

test "calc: a value on a digit's edge says so with ≈, and never a wrong digit" {
    const cases = [_][2][]const u8{
        .{ "sin(1)^2+cos(1)^2", "\u{2248} 1" },
        .{ "sin(1)^2+cos(1)^2-1", "\u{2248} 0" },
        .{ "exp(ln(2)+ln(3))", "\u{2248} 6" },
        .{ "ln(2)+ln(3)-ln(6)", "\u{2248} 0" },
        .{ "(\u{221a}2+\u{221a}3)^2 - 2*\u{221a}6", "\u{2248} 5" },
        .{ "tan(1)*cos(1)/sin(1)", "\u{2248} 1" },
        .{ "exp(pi)^2/exp(2*pi)", "\u{2248} 1" },
        .{ "-(sin(2)^2+cos(2)^2)/4", "\u{2248} -0.25" },
        .{ "asin(sin(1/2))", "\u{2248} 0.5" },
        .{ "exp(1000)+1.5-exp(1000)", "\u{2248} 1.5" },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const t0 = std.Io.Timestamp.now(testing.io, .awake);
        const w = try calculate(arena.allocator(), c[0], 30, null);
        try testing.expectEqualStrings(c[1], w.text);
        try testing.expect(w.approx and !w.whole);
        // Quickly: a few rounds, the last at a few thousand bits.
        try testing.expect(millisSince(t0) < 20_000);
    }
    // Not on an edge: a fraction this file did not see is one still
    // gives its digits, which are right.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const w = try calculate(arena.allocator(), "1/3 + sin(1)^2+cos(1)^2", 20, null);
    try testing.expectEqualStrings("1.3333333333333333333\u{2026}", w.text);
    try testing.expect(!w.approx and !w.whole);
}

/// The significant digits of a written answer (or of a reference
/// `d.ddd…e+N`), and the place of the first.
const Digits = struct { neg: bool, sig: []const u8, e: i64 };

fn digitsOf(a: Allocator, text: []const u8) !Digits {
    var minus = false;
    var all: std.ArrayList(u8) = .empty;
    var ip: ?usize = null;
    var i: usize = 0;
    var e: i64 = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '-') minus = true else if (c == '.') ip = all.items.len else if (c >= '0' and c <= '9') {
            try all.append(a, c);
        } else if (c == 'e') {
            e = try std.fmt.parseInt(i64, text[i + 1 ..], 10);
            break;
        }
    }
    const int_len = ip orelse all.items.len;
    const f = std.mem.indexOfNone(u8, all.items, "0") orelse return .{ .neg = minus, .sig = "", .e = 0 };
    return .{ .neg = minus, .sig = all.items[f..], .e = @as(i64, @intCast(int_len)) - 1 - @as(i64, @intCast(f)) + e };
}

/// Whether two fractions agree to about 55 significant digits of `ref`.
fn closeTo(a: Allocator, x: Num, ref: Num, ref_e: i64) !bool {
    var diff = try sub(a, x, ref);
    diff = try absNum(a, diff);
    const tol = try pow(a, try Num.fromInt(a, 10), try Num.fromInt(a, ref_e - 55));
    return try order(a, diff, tol) != .gt;
}

test "calc: irrational answers' digits are the value's, against Python's decimal" {
    // tools/calc-irrational-fixture.py: expressions over every
    // function, worked out in Python's decimal at 160 digits with its
    // own roots, exponentials and logarithms, and pi, sin, cos, atan
    // and asin made in ways this file does not use (see the script).
    // Each value is its first 60 digits, cut. What is written here to
    // 50 figures must be the start of them; an answer found to be a
    // fraction, or marked ≈, must be that close to them.
    const fixture = @embedFile("testdata/calc-irrational.txt");
    var lines = std.mem.tokenizeScalar(u8, fixture, '\n');
    var checked: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "e\t")) continue;
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var parts = std.mem.splitScalar(u8, line[2..], '\t');
        const src = parts.next().?;
        const want = parts.next().?;
        const ref = try digitsOf(a, want);
        const ref_num = (try eval(a, want, null)).q;
        const v = eval(a, src, null) catch |err| {
            std.debug.print("calc: {s} failed with {t}\n", .{ src, err });
            return err;
        };
        if (v.isRational()) {
            if (!try closeTo(a, v.q, ref_num, ref.e)) {
                std.debug.print("calc: {s} came to the fraction {s}, not {s}\n", .{ src, (try write(a, v.q, 60)).text, want });
                return error.WrongAnswer;
            }
        } else {
            const w = writeVal(a, v, 50) catch |err| {
                std.debug.print("calc: {s} failed with {t}\n", .{ src, err });
                return err;
            };
            if (w.approx) {
                const near = (try eval(a, w.text["\u{2248} ".len..], null)).q;
                if (!try closeTo(a, near, ref_num, ref.e)) {
                    std.debug.print("calc: {s} came to {s}, which is not near {s}\n", .{ src, w.text, want });
                    return error.WrongAnswer;
                }
            } else {
                const got = try digitsOf(a, w.text);
                if (got.neg != ref.neg or got.e != ref.e or got.sig.len != 50 or !std.mem.startsWith(u8, ref.sig, got.sig)) {
                    std.debug.print("calc: {s} came to {s}, not {s}\n", .{ src, w.text, want });
                    return error.WrongDigits;
                }
            }
        }
        checked += 1;
    }
    try testing.expect(checked >= 400);
}

test "calc: each function's interval holds its value, and narrows with more bits" {
    // The same fixture's `f` lines: a function at one argument, the
    // value cut to 60 digits. The argument goes in as an interval
    // around it (the fraction rounded both ways), and what comes out
    // must hold the value at every precision, and be narrower at more.
    const fixture = @embedFile("testdata/calc-irrational.txt");
    var lines = std.mem.tokenizeScalar(u8, fixture, '\n');
    var checked: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "f\t")) continue;
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var parts = std.mem.splitScalar(u8, line[2..], '\t');
        const f = parts.next().?;
        const arg = (try eval(a, parts.next().?, null)).q;
        const want = parts.next().?;
        const ref = try digitsOf(a, want);
        const ref_num = (try eval(a, want, null)).q;
        // The value is within 10^(e-59) of the cut digits.
        const slack = try pow(a, try Num.fromInt(a, 10), try Num.fromInt(a, ref.e - 58));
        var width: ?Num = null;
        for ([_]usize{ 64, 128, 256 }) |p| {
            var ev: Ev = .{ .a = a, .p = p };
            const x = try ev.rat(arg);
            const r = try switch (std.meta.stringToEnum(Func, f).?) {
                .exp => ev.exp(x),
                .ln => ev.ln(x),
                .sqrt => ev.sqrt(x),
                .sin => ev.sinCos(x, 0),
                .cos => ev.sinCos(x, 1),
                .atan => ev.atan(x),
                .asin => ev.asin(x),
                .acos => ev.acos(x),
                else => unreachable,
            };
            const lo = try dyNum(a, r.lo);
            const hi = try dyNum(a, r.hi);
            if (try order(a, lo, try add(a, ref_num, slack)) == .gt or try order(a, hi, try sub(a, ref_num, slack)) == .lt) {
                std.debug.print("calc: {s}({s}) at {d} bits is [{s}, {s}], which does not hold {s}\n", .{ f, (try write(a, arg, 30)).text, p, (try write(a, lo, 70)).text, (try write(a, hi, 70)).text, want });
                return error.NotHeld;
            }
            const wd = try sub(a, hi, lo);
            if (width) |prev| if (try order(a, wd, prev) != .lt and !wd.isZero()) {
                std.debug.print("calc: {s}({s}) is no narrower at {d} bits\n", .{ f, (try write(a, arg, 30)).text, p });
                return error.NotNarrower;
            };
            width = wd;
        }
        // And at 256 bits it is narrow: 50 digits' worth of the value.
        const tol = try pow(a, try Num.fromInt(a, 10), try Num.fromInt(a, ref.e - 50));
        try testing.expect(try order(a, width.?, tol) == .lt);
        checked += 1;
    }
    try testing.expect(checked >= 300);
}

test "calc: hard values take a moment, not long" {
    const cases = [_][]const u8{ "(1+1/1e9)^1e9", "9^9^9", "pi^(10^9)", "pi^pi", "sin(1e6)", "sin(10^1000)", "sin(10^5000)", "exp(99999.5)", "ln(10^100000)", "atan(pi*10^-1000)", "sin(pi*10^-2000+1/2)", "\u{221a}(10^40+1)" };
    for (cases) |src| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const t0 = std.Io.Timestamp.now(testing.io, .awake);
        const w = try calculate(arena.allocator(), src, 40, null);
        try testing.expect(!w.approx);
        try testing.expect(millisSince(t0) < 20_000);
    }
}

test "calc: a power too large to be exact is written in digits, and small ones stay exact" {
    // The exact answer of each of these is a whole number or a fraction
    // of millions or billions of digits. Their first figures, from
    // Python's decimal (prec 100, Emax 10^15):
    const cases = [_][2][]const u8{
        // 2.71828182709990432237664402386033286282501316408961859406939
        .{ "(1+1/1e9)^1e9", "2.71828182709990432237664402386\u{2026}" },
        // 9.0498173063608003013964026677087073562487623880180026759109E+3010299
        .{ "2^(10^7)", "9.04981730636080030139640266770\u{2026}e+3010299" },
        // 1.1049946823756706658932674578316163700301430567311046967026E-3010300
        .{ "(1/2)^(10^7)", "1.10499468237567066589326745783\u{2026}e-3010300" },
        // 4.2812477317574704803698711593056352133905548224144351417475E+369693099
        .{ "9^9^9", "4.28124773175747048036987115930\u{2026}e+369693099" },
        // -2.7182818298181861494765483462369768866853460269146317581590
        .{ "(-(1+1/1e9))^(1e9+1)", "-2.71828182981818614947654834623\u{2026}" },
        // -1.8099634612721600602792805335417414712497524776036005351821E+3010300
        .{ "(-2)^(10^7+1)", "-1.80996346127216006027928053354\u{2026}e+3010300" },
        // 4.9446306247541824510736123110817839674699636593640396753011E+497149872
        .{ "pi^(10^9)", "4.94463062475418245107361231108\u{2026}e+497149872" },
        // 1.3453488251275800851362856972868577651386790040122234086528E+1505150
        .{ "\u{221a}2^(10^7+1)", "1.34534882512758008513628569728\u{2026}e+1505150" },
        // A power of ten on a digit's edge: never seen to be exactly it.
        .{ "10^(10^6)", "\u{2248} 1e+1000000" },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const w = try calculate(arena.allocator(), c[0], 30, null);
        testing.expectEqualStrings(c[1], w.text) catch |err| {
            std.debug.print("calc: {s}\n", .{c[0]});
            return err;
        };
        try testing.expect(!w.whole);
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k = try calculate(a, "2^10", 30, null);
    try testing.expectEqualStrings("1024", k.text);
    try testing.expect(k.whole);
    const f = try calculate(a, "(2/3)^3", 30, null);
    try testing.expectEqualStrings("0.(296)", f.text);
    try testing.expectEqualStrings("8/27", f.fraction);
    // Under the bound, a power is still a fraction: 2^100000 is exact.
    try testing.expect((try eval(a, "2^100000", null)).isRational());
    try testing.expect(!(try eval(a, "2^(10^7)", null)).isRational());
}

test "calc: a kept value is bytes that make the same value again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "0",              "-7",                  "1/3",        "-22/7",             "123456789012345678901234567890/7",
        "pi",             "-3*pi/4",             "sqrt(2)",    "2*sqrt(18)/3",      "e",
        "exp(-1/2)",      "ln(2)",               "-ln(10)/3",  "sqrt(2) + sqrt(3)", "sin(1)^2 + cos(1)^2",
        "2^(1/3)",        "(1 + 1/1e9)^1e9",     "pi/sqrt(2)", "abs(sin(-1))",      "1/(pi + 1)",
        "atan(1/2) - pi", "(sqrt(2) + 1)^(2/3)", "log(7)",     "-asin(1/3) * e",    "tan(1)^3 / 2",
    }) |src| {
        const v = eval(a, src, null) catch |e| {
            std.debug.print("{s}: {}\n", .{ src, e });
            return e;
        };
        const flat = try flatten(a, v);
        const back = try unflatten(a, flat);
        try testing.expectEqualSlices(u8, flat, try flatten(a, back));
        const want = try writeVal(a, v, 30);
        try testing.expectEqualStrings(want.text, (try writeVal(a, back, 30)).text);
        // And as text: what to-data saves, read back.
        const text = try source(a, v);
        const again = eval(a, text, null) catch |e| {
            std.debug.print("{s} -> {s}: {}\n", .{ src, text, e });
            return e;
        };
        try testing.expectEqualStrings(want.text, (try writeVal(a, again, 30)).text);
        try testing.expectEqual(std.math.Order.eq, compare(a, v, again) catch |e| blk: {
            // A tree against its own reading is not always seen equal.
            try testing.expectEqual(Error.Undecidable, e);
            break :blk .eq;
        });
    }
    try testing.expectEqualStrings("1/3", try source(a, try eval(a, "2/6", null)));
    try testing.expectEqualStrings("(-3/4)*pi", try source(a, try eval(a, "-3*pi/4", null)));
    try testing.expectEqualStrings("((sqrt(2)) + (sqrt(3)))", try source(a, try eval(a, "sqrt(2) + sqrt(3)", null)));
    // Squaring an expression doubles its steps: refused, not grown.
    var x = try eval(a, "sqrt(2) + sqrt(3)", null);
    var i: usize = 0;
    var err: ?Error = null;
    while (i < 30) : (i += 1) {
        x = try vMul(a, x, x);
        _ = flatten(a, x) catch |e| {
            err = e;
            break;
        };
    }
    try testing.expectEqual(@as(?Error, Error.TooLarge), err);
    try testing.expect(i < 15);
}

test "calc: compare is exact or says it cannot tell" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8, ?std.math.Order };
    for ([_]Case{
        .{ "0.1 + 0.2", "0.3", .eq },
        .{ "1/3", "0.3333333333333333", .gt },
        .{ "-1/2", "-1/3", .lt },
        .{ "pi", "355/113", .lt },
        .{ "pi/2", "pi/3", .gt },
        .{ "sqrt(2)", "1.41421356237", .gt },
        .{ "sqrt(2)*sqrt(8)", "4", .eq },
        .{ "sqrt(2) + sqrt(3)", "pi", .gt },
        .{ "e^100", "e^100 + 1/10^50", .lt },
        .{ "sin(1)^2 + cos(1)^2", "1", null },
        .{ "sqrt(2) + sqrt(3)", "sqrt(3) + sqrt(2)", null },
    }) |c| {
        const x = try eval(a, c[0], null);
        const y = try eval(a, c[1], null);
        if (c[2]) |want| {
            try testing.expectEqual(want, try compare(a, x, y));
            try testing.expectEqual(want.invert(), try compare(a, y, x));
        } else try testing.expectError(Error.Undecidable, compare(a, x, y));
    }
    try testing.expectEqual(@as(i32, -1), try signVal(a, try eval(a, "1 - pi/3", null)));
    // A value that can be worked out, and one that cannot.
    try check(a, try eval(a, "sin(1)^2 + cos(1)^2 - 1", null));
    try check(a, try eval(a, "1/(pi - 3)", null));
    try testing.expectError(Error.Undecidable, check(a, try eval(a, "1/(sin(1)^2 + cos(1)^2 - 1)", null)));
    try testing.expectEqual(@as(i32, 0), try signVal(a, try eval(a, "0", null)));
}

test "calc: whole numbers and doubles of a value, or a refusal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const W = struct { []const u8, Rounding, []const u8 };
    for ([_]W{
        .{ "-7/2", .floor, "-4" },               .{ "-7/2", .ceil, "-3" },           .{ "-7/2", .trunc, "-3" },
        .{ "-7/2", .round, "-4" },               .{ "5/2", .round, "3" },            .{ "7/3", .round, "2" },
        .{ "8", .floor, "8" },                   .{ "pi*10^6", .floor, "3141592" },  .{ "pi*10^6", .round, "3141593" },
        .{ "-pi", .trunc, "-3" },                .{ "-pi", .floor, "-4" },           .{ "e^100", .floor, "26881171418161354484126255515800135873611118" },
        .{ "sin(1)^2 + cos(1)^2", .round, "1" }, .{ "1/(10^30 + pi)", .floor, "0" }, .{ "-1/(10^30 + pi)", .floor, "-1" },
    }) |c| {
        const w = try toWhole(a, try eval(a, c[0], null), c[1]);
        try testing.expect(w.isRational() and w.q.isWhole());
        try testing.expectEqualStrings(c[2], try dec(a, w.q.n));
    }
    // On the edge and not seen to be: refused.
    try testing.expectError(Error.Undecidable, toWhole(a, try eval(a, "sin(1)^2 + cos(1)^2", null), .floor));
    try testing.expectError(Error.Undecidable, toWhole(a, try eval(a, "sin(1)^2 + cos(1)^2 - 1/2", null), .round));

    const F = struct { []const u8, f64 };
    for ([_]F{
        .{ "1/10", 0.1 },                                  .{ "1/3", 1.0 / 3.0 },                     .{ "-2/3", -2.0 / 3.0 },
        .{ "pi", std.math.pi },                            .{ "sqrt(2)", @sqrt(2.0) },                .{ "e", std.math.e },
        .{ "2^-1074", 0x1p-1074 },                         .{ "3*2^-1076", 0x1p-1074 },               .{ "1/10^400", 0 },
        .{ "2^1023*(2 - 2^-52)", std.math.floatMax(f64) }, .{ "9007199254740993", 9007199254740992 }, .{ "9007199254740995", 9007199254740996 },
        .{ "ln(2)", std.math.ln2 },
    }) |c| {
        try testing.expectEqual(c[1], try toFloat(a, try eval(a, c[0], null)));
    }
    try testing.expectError(Error.TooLarge, toFloat(a, try eval(a, "10^400", null)));
    try testing.expectError(Error.TooLarge, toFloat(a, try eval(a, "e^1000", null)));
    try testing.expectEqual(@as(f64, 1), try toFloat(a, try eval(a, "sin(1)^2 + cos(1)^2", null)));
}
