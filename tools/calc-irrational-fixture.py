#!/usr/bin/env python3
"""Write lib/testdata/calc-irrational.txt: lib/calc.zig's roots, logs
and trigonometry held to numbers worked out another way.

    python3 tools/calc-irrational-fixture.py

Everything here is Python's `decimal` at 160 digits, sharing no code
or method with the calculator where that could be helped:

- square roots, e^x, ln x and log10 x are decimal's own, correctly
  rounded;
- pi is the Gauss-Legendre iteration (the calculator uses Machin's
  formula), checked against Machin's in decimal;
- sin and cos are their Taylor series after taking out whole turns of
  2 pi (the calculator takes out quarter turns, in binary), checked by
  sin^2 + cos^2 = 1;
- atan and asin are Newton's method on sin and cos (the calculator
  sums atan's series), checked by 4 atan(1) = pi and asin(sin x) = x.

Two kinds of line:

    e<TAB>expression<TAB>value
    f<TAB>function<TAB>argument<TAB>value

`value` is the first 60 significant digits, cut and not rounded, as
d.ddd...e+N. `e` lines are whole expressions in the calculator's
spelling: a fixed list, then random ones over every function with
arguments inside its domain. `f` lines are one function at one
argument, for the test that each function's interval holds the value.

The seed is fixed: the file is the same every time.
"""
import math
import random
from decimal import Decimal as D, getcontext, localcontext, Context, ROUND_DOWN

getcontext().prec = 160
rnd = random.Random(20261210)


def pi_agm():
    with localcontext() as c:
        c.prec += 20
        a, b, t, p = D(1), D(1) / D(2).sqrt(), D(1) / 4, D(1)
        for _ in range(12):
            an = (a + b) / 2
            b = (a * b).sqrt()
            t -= p * (a - an) ** 2
            a = an
            p *= 2
        r = (a + b) ** 2 / (4 * t)
    return +r


PI = pi_agm()


def sincos(x):
    with localcontext() as c:
        c.prec += 40
        twopi = 2 * PI
        k = (x / twopi).to_integral_value()
        y = x - k * twopi
        y2 = y * y
        eps = D(10) ** (-(c.prec + 5))
        s, t, n = y, y, 1
        while True:
            t = -t * y2 / ((n + 1) * (n + 2))
            n += 2
            if abs(t) < eps:
                break
            s += t
        co, t, n = D(1), D(1), 0
        while True:
            t = -t * y2 / ((n + 1) * (n + 2))
            n += 2
            if abs(t) < eps:
                break
            co += t
    return +s, +co


def sin(x):
    return sincos(x)[0]


def cos(x):
    return sincos(x)[1]


def tan(x):
    s, c = sincos(x)
    return s / c


def atan(x):
    with localcontext() as c:
        c.prec += 20
        y = D(math.atan(float(x)))
        for _ in range(10):
            s, co = sincos(y)
            y = y - (s - x * co) / (co + x * s)
    return +y


def asin(x):
    with localcontext() as c:
        c.prec += 20
        y = D(math.asin(float(x)))
        for _ in range(10):
            s, co = sincos(y)
            y = y - (s - x) / co
    return +y


def acos(x):
    return PI / 2 - asin(x)


def machin():
    def atan_inv(n):
        x = D(1) / n
        s, t, k = D(0), x, 0
        while abs(t) > D(10) ** -170:
            s += (-1) ** k * t / (2 * k + 1)
            t = t * x * x
            k += 1
        return s
    with localcontext() as c:
        c.prec += 20
        return +(16 * atan_inv(5) - 4 * atan_inv(239))


# The references checked against each other before anything is written.
assert abs(machin() - PI) < D(10) ** -150, "pi: AGM and Machin differ"
assert abs(4 * atan(D(1)) - PI) < D(10) ** -150, "atan(1) is not pi/4"
for v in ["1", "0.5", "-3.7", "1000000", "1e100", "12345.678"]:
    s, c = sincos(D(v))
    assert abs(s * s + c * c - 1) < D(10) ** -150, "sin^2 + cos^2 at " + v
for v in ["0.1", "0.5", "-0.7", "0.9"]:
    assert abs(sin(asin(D(v))) - D(v)) < D(10) ** -150, "sin(asin " + v + ")"
    assert abs(tan(atan(D(v) * 7)) - D(v) * 7) < D(10) ** -145, "tan(atan " + v + ")"


def cut60(v):
    """The first 60 significant digits of v, cut: d.ddd...e+N."""
    t = Context(prec=60, rounding=ROUND_DOWN).plus(v)
    sign, digits, exp = t.as_tuple()
    ds = "".join(map(str, digits)).ljust(60, "0")
    e = exp + len(digits) - 1
    return "%s%s.%se%+d" % ("-" if sign else "", ds[0], ds[1:], e)


FIXED = [
    ("√2", D(2).sqrt()),
    ("pi", PI),
    ("e", D(1).exp()),
    ("ln 2", D(2).ln()),
    ("sin 1", sin(D(1))),
    ("cos 1", cos(D(1))),
    ("tan 1", tan(D(1))),
    ("atan 2", atan(D(2))),
    ("exp(10)", D(10).exp()),
    ("exp(-10)", D(-10).exp()),
    ("ln(1e-20)", D("1e-20").ln()),
    ("2^0.5", D(2).sqrt()),
    ("pi^pi", PI ** PI),
    ("sin(1e6)", sin(D(10) ** 6)),
    ("sin(10^100)", sin(D(10) ** 100)),
    ("√(10^40+1)", (D(10) ** 40 + 1).sqrt()),
    ("e^pi - pi", D(1).exp() ** PI - PI),
    ("ln(ln(ln(10^20)))", D(10 ** 20).ln().ln().ln()),
    ("sin(cos(tan(1)))", sin(cos(tan(D(1))))),
    ("√(2+√(2+√2))", (2 + (2 + D(2).sqrt()).sqrt()).sqrt()),
    ("asin(0.3) + acos(0.3)", PI / 2),
    ("atan(1/7) + atan(3/4)", atan(D(1) / 7) + atan(D(3) / 4)),
    ("exp(-1000)", D(-1000).exp()),
    ("exp(1000)/exp(999)", D(1).exp()),
    ("log(2)", D(2).log10()),
    ("2^(1/3)", D(2) ** (D(1) / 3)),
    ("(-2)^(1/3)", -(D(2) ** (D(1) / 3))),
    ("10^(1/7)", D(10) ** (D(1) / 7)),
    ("sin(355)", sin(D(355))),
    ("tan(355/226)", tan(D(355) / 226)),
    ("cos(1e-30)", cos(D("1e-30"))),
    ("1 - cos(1e-10)", 1 - cos(D("1e-10"))),
    ("sin(1e-20)/1e-20", sin(D("1e-20")) / D("1e-20")),
    ("acos(-0.999)", acos(D("-0.999"))),
    ("asin(1e-9)", asin(D("1e-9"))),
    ("atan(1e9)", atan(D("1e9"))),
    ("atan(-1e-9)", atan(D("-1e-9"))),
    ("ln(1.000001)", D("1.000001").ln()),
    ("sin(17°)", sin(17 * PI / 180)),
    ("√3^√3", D(3).sqrt() ** D(3).sqrt()),
    ("pi*10^100", PI * D(10) ** 100),
    ("1/pi", 1 / PI),
    ("abs(sin(4))", abs(sin(D(4)))),
    ("exp(ln(7)/3)", D(7) ** (D(1) / 3)),
    ("e^2 * e^3 / e", D(4).exp()),
    ("pi + e", PI + D(1).exp()),
]


# ---- random expressions: (calculator's spelling, value), or None

def number():
    k = rnd.random()
    if k < 0.4:
        n = rnd.choice([1, 2, 3, 5, 7, 10, 12, 30, 45, 100, rnd.randrange(1, 1000)])
        return str(n), D(n)
    if k < 0.75:
        s = "%d.%s" % (rnd.randrange(0, 20), "".join(rnd.choice("0123456789") for _ in range(rnd.randrange(1, 5))))
        return s, D(s)
    if k < 0.85:
        return rnd.choice([("pi", PI), ("π", PI), ("e", D(1).exp())])
    if k < 0.92:
        n = rnd.randrange(1, 360)
        return "%d°" % n, n * PI / 180
    p, q = rnd.randrange(1, 20), rnd.randrange(2, 12)
    return "(%d/%d)" % (p, q), D(p) / q


FUNCS = ["sqrt", "√", "exp", "ln", "log", "sin", "cos", "tan", "asin", "acos", "atan", "abs"]


def ok(v):
    return v == 0 or (D("1e-40") < abs(v) < D("1e40"))


def func(depth):
    f = rnd.choice(FUNCS)
    for _ in range(20):
        c, v = expr(depth - 1)
        try:
            if f in ("sqrt", "√"):
                if v < 0:
                    continue
                r = v.sqrt()
            elif f == "exp":
                if abs(v) > 100:
                    continue
                r = v.exp()
            elif f in ("ln", "log"):
                if v < D("1e-12"):
                    continue
                r = v.ln() if f == "ln" else v.log10()
            elif f == "sin":
                if abs(v) > 10 ** 6:
                    continue
                r = sin(v)
            elif f == "cos":
                if abs(v) > 10 ** 6:
                    continue
                r = cos(v)
            elif f == "tan":
                if abs(v) > 10 ** 6 or abs(cos(v)) < D("1e-6"):
                    continue
                r = tan(v)
            elif f in ("asin", "acos"):
                if abs(v) > D("0.99"):
                    continue
                r = asin(v) if f == "asin" else acos(v)
            elif f == "atan":
                r = atan(v)
            else:
                r = abs(v)
        except Exception:
            continue
        if not ok(r):
            continue
        if f == "√":
            return "√(" + c + ")", r
        return "%s(%s)" % (f, c), r
    return number()


def power(depth):
    for _ in range(20):
        bc, bv = expr(depth - 1)
        if bv <= D("0.01"):
            continue
        k = rnd.random()
        if k < 0.3:
            n = rnd.choice([2, 3, -1, -2])
            yc, yv = str(n), D(n)
        elif k < 0.6:
            p, q = rnd.choice([(1, 2), (1, 3), (2, 3), (3, 2), (1, 5), (-1, 2), (5, 7)])
            yc, yv = "(%d/%d)" % (p, q), D(p) / q
        else:
            yc, yv = expr(depth - 1)
            yc = "(" + yc + ")"
        if abs(yv * bv.ln()) > 80:
            continue
        r = bv ** yv
        if ok(r):
            return "(%s)^%s" % (bc, yc), r
    return number()


def expr(depth):
    if depth <= 0 or rnd.random() < 0.25:
        return number()
    k = rnd.random()
    if k < 0.55:
        return func(depth)
    if k < 0.7:
        return power(depth)
    for _ in range(20):
        a, av = expr(depth - 1)
        b, bv = expr(depth - 1)
        op = rnd.choice("+-*/")
        if op == "+":
            r = av + bv
        elif op == "-":
            r = av - bv
        elif op == "*":
            r = av * bv
        else:
            if abs(bv) < D("1e-12"):
                continue
            r = av / bv
        # Sums that cancel to near nothing are the boundary test's
        # business, not this one's.
        if op in "+-" and r != 0 and abs(r) < (abs(av) + abs(bv)) * D("1e-20"):
            continue
        if ok(r):
            return "(%s %s %s)" % (a, op, b), r
    return number()


lines = []
for c, v in FIXED:
    lines.append("e\t%s\t%s" % (c, cut60(+v)))
seen = set()
n_random = 0
while n_random < 400:
    c, v = expr(3)
    # A bare number is the other fixture's business.
    if c in seen or len(c) > 200 or v == 0 or "(" not in c:
        continue
    seen.add(c)
    lines.append("e\t%s\t%s" % (c, cut60(+v)))
    n_random += 1


# ---- one function at one argument

def arg(lo_exp, hi_exp, signed):
    m = "%d.%s" % (rnd.randrange(1, 10), "".join(rnd.choice("0123456789") for _ in range(rnd.randrange(1, 12))))
    s = "%se%d" % (m, rnd.randrange(lo_exp, hi_exp + 1))
    if signed and rnd.random() < 0.5:
        s = "-" + s
    return s


points = []
for _ in range(40):
    a = arg(-8, 1, True)
    if abs(D(a)) <= 100:
        points.append(("exp", a, D(a).exp()))
    a = arg(-10, 10, False)
    points.append(("ln", a, D(a).ln()))
    a = arg(-10, 10, False)
    points.append(("sqrt", a, D(a).sqrt()))
    a = arg(-8, 5, True)
    points.append(("sin", a, sin(D(a))))
    a = arg(-8, 5, True)
    points.append(("cos", a, cos(D(a))))
    a = arg(-8, 4, True)
    points.append(("atan", a, atan(D(a))))
    a = arg(-8, -1, True)
    points.append(("asin", a, asin(D(a))))
    a = arg(-8, -1, True)
    points.append(("acos", a, acos(D(a))))
for f, a, v in points:
    lines.append("f\t%s\t%s\t%s" % (f, a, cut60(+v)))

open("lib/testdata/calc-irrational.txt", "w").write("\n".join(lines) + "\n")
print("calc irrational fixture: %d expressions (%d fixed), %d function values"
      % (len(FIXED) + n_random, len(FIXED), len(points)))
