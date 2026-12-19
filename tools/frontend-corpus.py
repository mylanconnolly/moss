#!/usr/bin/env python3
"""Synthetic sources of the shapes minifiers emit, for the script
engine's front-end table (`JS_FRONTEND=1 zig build js -- FILES`):

    tools/frontend-corpus.py OUTDIR [SCALE]

writes, each about SCALE (default 1) megabytes:
  chains.js     long comma and conditional chains (a minifier's switch)
  literals.js   huge object and array literals (data tables, configs)
  iifes.js      deeply nested IIFEs and module wrappers, `!function(){}()`
  strings.js    long string and template literals, with and without escapes
  regexps.js    regular expression literals among divisions
  functions.js  thousands of small functions and arrows, a few called
Every file is valid script code that runs to completion with no output.
"""
import os
import random
import sys

random.seed(7)
ID = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_$"


def ident(i):
    s = ""
    i += 1
    while i:
        i, r = divmod(i - 1, len(ID))
        s = ID[r] + s
    return s


def chains(target):
    out = ["var r=0;"]
    n = 0
    while sum(len(x) for x in out) < target:
        k = n % 400
        terms = ",".join("r=r+%d" % j for j in range(20))
        cond = "".join("x===%d?%d:" % (j, j * 3) for j in range(60)) + "0"
        out.append("function c%d(x){return %s,%s}" % (n, terms, cond))
        out.append("r+=c%d(%d)?1:0,r=r>%d?r-1:r+1;" % (n, k, k))
        n += 1
    return "".join(out)


def literals(target):
    out = []
    n = 0
    while sum(len(x) for x in out) < target:
        props = ",".join('%s:{id:%d,name:"%s",tags:["a","b",%d],on:!%d,v:%d.%d}' % (ident(j), j, ident(j * 7), j, j % 2, j, j % 10) for j in range(200))
        arr = ",".join(str((j * 7919) % 100003) for j in range(400))
        out.append("var t%d=(()=>({%s}))(),a%d=[%s];" % (n, props, n, arr))
        n += 1
    return "".join(out)


def iifes(target):
    out = []
    n = 0
    while sum(len(x) for x in out) < target:
        depth = 12
        s = "var v%d=" % n
        for d in range(depth):
            s += "(function(%s){var %s=%d;" % (ident(d), ident(d + 30), d)
            s += "function g%d(q){return q+%s}" % (d, ident(d + 30))
        s += "return 1"
        for d in reversed(range(depth)):
            s += "})(%d)" % d
            if d:
                s = s  # the call is the inner function's value
        out.append(s + ";")
        out.append("!function(e){var t={};function n(r){return t[r]||e[r]}n.m=e}({});")
        out.append("(()=>{const x=[1,2,3].map(y=>y*2);return x})();")
        n += 1
    return "".join(out)


def strings(target):
    out = []
    n = 0
    plain = "the quick brown fox jumps over the lazy dog " * 8
    esc = "line\\nbreak\\t\\u00e9\\x41 \\\"quoted\\\" " * 6
    while sum(len(x) for x in out) < target:
        out.append('var s%d="%s",e%d="%s",' % (n, plain, n, esc))
        out.append("u%d=`%s${s%d.length}%s${e%d}`," % (n, plain, n, plain, n))
        out.append("w%d='%s';" % (n, plain.replace(" ", "-")))
        n += 1
    return "".join(out)


def regexps(target):
    out = []
    n = 0
    pats = ["/^[a-z0-9_-]+$/i", "/\\s+/g", "/(\\d{1,3})(?=(\\d{3})+$)/g", "/[/\\]]+/", "/^(?:https?:)?\\/\\//", "/[\\u0300-\\u036f]/g"]
    while sum(len(x) for x in out) < target:
        p = pats[n % len(pats)]
        out.append("var x%d=%s.test('a b')?%d/2/1:%d/4;var y%d=('a b c'.replace(%s,'-')).length/3;" % (n, p, n, n, n, p))
        n += 1
    return "".join(out)


def functions(target):
    out = []
    n = 0
    while sum(len(x) for x in out) < target:
        a, b, c = ident(n % 50), ident(n % 50 + 1), ident(n % 50 + 2)
        out.append("function f%d(%s,%s){var %s=%s+%s;if(%s>%d)return %s*2;for(var i=0;i<%s;i++)%s+=i;return %s}" % (n, a, b, c, a, b, c, n, c, b, c, c))
        out.append("var g%d=(%s,%s)=>%s?%s.x:%s.y,h%d=function(%s){return this.v+%s};" % (n, a, b, a, b, b, n, a, a))
        out.append("var o%d={m(%s){return %s},get p(){return %d},set p(%s){}};" % (n, a, a, n, a))
        if n % 50 == 0:
            out.append("f%d(1,2);g%d(1,{x:1});" % (n, n))
        n += 1
    return "".join(out)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    outdir = sys.argv[1]
    scale = float(sys.argv[2]) if len(sys.argv) > 2 else 1.0
    target = int(scale * 1_000_000)
    os.makedirs(outdir, exist_ok=True)
    for name, gen in [("chains", chains), ("literals", literals), ("iifes", iifes), ("strings", strings), ("regexps", regexps), ("functions", functions)]:
        text = gen(target)
        with open(os.path.join(outdir, name + ".js"), "w") as f:
            f.write(text)
        print("%s.js %d bytes" % (name, len(text)))


if __name__ == "__main__":
    main()
