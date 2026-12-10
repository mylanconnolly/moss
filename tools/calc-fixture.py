#!/usr/bin/env python3
"""Write lib/testdata/calc-fixture.txt: what lib/calc.zig is held to.

    python3 tools/calc-fixture.py

Expressions made at random, each worked out with Python's
`fractions.Fraction`: exact arithmetic that shares no code with the
calculator. A line is `expression<TAB>n/d`, the answer in lowest terms,
or `expression<TAB>!` where the expression divides by zero.

The expression is written twice from the same random choices: once in
the calculator's spelling, once in Python's, with every number a
Fraction. Which of them binds tighter is left to each language, so the
calculator's order of operations is tested against Python's: the two
agree on + - * /, on a power binding tighter than a minus before it
(-2^2 is -4) and on powers grouping from the right.

The seed is fixed: the file is the same every time.
"""
import random
from fractions import Fraction

rnd = random.Random(20261210)


def number():
    """A literal: (calculator's spelling, Python's)."""
    kind = rnd.random()
    if kind < 0.45:
        s = str(rnd.choice([0, 1, 2, 3, 7, 10, 12, 97, 100, 1000, rnd.randrange(10**6), rnd.randrange(10**18)]))
    elif kind < 0.85:
        s = "%d.%s" % (rnd.randrange(1000), "".join(rnd.choice("0123456789") for _ in range(rnd.randrange(1, 9))))
        if rnd.random() < 0.15:
            s = s[s.index("."):] if s.startswith("0.") else s
    else:
        s = "%de%d" % (rnd.randrange(1, 999), rnd.randrange(-12, 13))
    py = "Fraction('%s')" % (("0" + s) if s.startswith(".") else s)
    if rnd.random() < 0.08:
        return s + "%", "(%s/100)" % py
    return s, py


def atom(depth):
    if depth > 0 and rnd.random() < 0.35:
        c, p = expr(depth - 1)
        return "(" + c + ")", "(" + p + ")"
    return number()


def power(depth):
    c, p = atom(depth)
    if rnd.random() < 0.18:
        # A whole exponent, small enough to work out, of either sign,
        # sometimes a power itself (grouping from the right).
        e = rnd.choice([0, 1, 2, 3, 4, 5, -1, -2, -3])
        if rnd.random() < 0.2 and e >= 0:
            f = rnd.choice([0, 1, 2])
            return "%s^%d^%d" % (c, e, f), "%s**%d**%d" % (p, e, f)
        return "%s^%d" % (c, e), "%s**%d" % (p, e)
    return c, p


def signed(depth):
    c, p = power(depth)
    if rnd.random() < 0.15:
        return "-" + c, "-" + p
    return c, p


def expr(depth):
    c, p = signed(depth)
    for _ in range(rnd.randrange(0, 4)):
        op = rnd.choice("+-*/")
        c2, p2 = signed(depth)
        sp = rnd.choice(["", " "])
        c = c + sp + op + sp + c2
        p = p + op + p2
    return c, p


lines = []
seen = set()
while len(lines) < 2500:
    c, p = expr(3)
    if c in seen or len(c) > 160:
        continue
    seen.add(c)
    try:
        v = eval(p, {"Fraction": Fraction})
    except ZeroDivisionError:
        lines.append("%s\t!" % c)
        continue
    if not isinstance(v, Fraction):
        v = Fraction(v)
    if v.numerator.bit_length() > 20000 or v.denominator.bit_length() > 20000:
        continue
    lines.append("%s\t%d/%d" % (c, v.numerator, v.denominator))
open("lib/testdata/calc-fixture.txt", "w").write("\n".join(lines) + "\n")
print("calc fixture: %d expressions, %d dividing by zero" % (len(lines), sum(1 for l in lines if l.endswith("\t!"))))
