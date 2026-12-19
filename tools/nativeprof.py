#!/usr/bin/env python3
"""Symbolise a native profile written by tools/nativeprof.zig.

    tools/nativeprof.py PROFILE [--top N] [--folded OUT] [--lines]
                                [--exe PATH] [--focus NAME]

Prints the samples by function: *self* (the function the PC was in,
the innermost inlined one named first: "inner < outer" when the
compiler inlined it), *total* (on the stack anywhere: needs a build
with frame pointers, `-Dframe-pointers`), and the hottest stacks.
`--lines` keys self time by source line instead; `--focus NAME` keeps
only the samples with NAME on the stack; `--folded` writes
flame-graph input (`a;b;c count`). Symbols come from llvm-addr2line
(`-f -i`, so inlined frames are named), found on PATH or under
/usr/lib/llvm/*/bin.
"""
import collections
import glob
import os
import shutil
import subprocess
import sys


def find_addr2line():
    p = shutil.which("llvm-addr2line")
    if p:
        return p
    for c in sorted(glob.glob("/usr/lib/llvm/*/bin/llvm-addr2line"), reverse=True):
        return c
    p = shutil.which("addr2line")
    if p:
        return p
    sys.exit("nativeprof: no llvm-addr2line or addr2line")


def short(name):
    # Zig's names are module paths: keep the last two parts.
    if name.startswith("??"):
        return name
    parts = name.split(".")
    return ".".join(parts[-2:]) if len(parts) > 2 else name


def symbolise(exe, base, addrs):
    """addr -> list of (function, file:line), innermost inlined first."""
    tool = find_addr2line()
    out = {}
    addrs = sorted(addrs)
    for i in range(0, len(addrs), 4000):
        chunk = addrs[i:i + 4000]
        args = [tool, "-a", "-f", "-i", "-C", "-e", exe] + ["0x%x" % (a - base) for a in chunk]
        r = subprocess.run(args, capture_output=True, text=True)
        cur = None
        lines = r.stdout.splitlines()
        j = 0
        while j < len(lines):
            ln = lines[j]
            if ln.startswith("0x"):
                cur = int(ln, 16) + base
                out[cur] = []
                j += 1
                continue
            fn = ln
            loc = lines[j + 1] if j + 1 < len(lines) else "??"
            out.setdefault(cur, []).append((fn, os.path.basename(loc)))
            j += 2
    return out


def main():
    argv = sys.argv[1:]
    if not argv:
        sys.exit(__doc__)
    path = argv[0]
    top = 30
    folded = None
    by_line = False
    exe = None
    focus = None
    callers = None
    i = 1
    while i < len(argv):
        a = argv[i]
        if a == "--top":
            top = int(argv[i + 1]); i += 2
        elif a == "--folded":
            folded = argv[i + 1]; i += 2
        elif a == "--lines":
            by_line = True; i += 1
        elif a == "--exe":
            exe = argv[i + 1]; i += 2
        elif a == "--focus":
            focus = argv[i + 1]; i += 2
        elif a == "--callers":
            callers = argv[i + 1]; i += 2
        else:
            sys.exit("nativeprof: unknown argument " + a)
    header = ""
    base = 0
    stacks = []
    for ln in open(path):
        ln = ln.rstrip("\n")
        if ln.startswith("#"):
            header = ln
        elif ln.startswith("exe "):
            if exe is None:
                exe = ln[4:]
        elif ln.startswith("map "):
            f = ln.split()
            lo = int(f[1].split("-")[0], 16)
            off = int(f[3], 16)
            # A position-independent executable: addresses less its base.
            if off == 0 and lo >= 0x500000000000:
                base = lo
        elif ln:
            f = ln.split()
            stacks.append((int(f[0]), [int(x, 16) for x in f[1:]]))
    # Callers are return addresses: the call is the byte before.
    addrs = set()
    for _, pcs in stacks:
        addrs.add(pcs[0])
        for pc in pcs[1:]:
            addrs.add(pc - 1)
    sym = symbolise(exe, base, addrs)

    def frames(pcs):
        """Every frame of a stack, innermost first, inlined ones expanded."""
        out = []
        for k, pc in enumerate(pcs):
            a = pc if k == 0 else pc - 1
            for fn, loc in sym.get(a, [("??", "??")]):
                out.append((short(fn), loc))
        return out

    total_n = sum(n for n, _ in stacks)
    if focus:
        stacks = [(n, pcs) for n, pcs in stacks if any(focus in f for f, _ in frames(pcs))]
    n_all = sum(n for n, _ in stacks)
    self_c = collections.Counter()
    tot_c = collections.Counter()
    stack_c = collections.Counter()
    for n, pcs in stacks:
        fr = frames(pcs)
        if not fr:
            continue
        inner = sym.get(pcs[0], [("??", "??")])
        if by_line:
            key = "%s %s" % (short(inner[0][0]), inner[0][1])
        else:
            key = short(inner[0][0])
            if len(inner) > 1:
                key += " < " + short(inner[-1][0])
        self_c[key] += n
        seen = set()
        for f, _ in fr:
            if f not in seen:
                seen.add(f)
                tot_c[f] += n
        # A stack row: the outermost real function of each physical frame.
        row = []
        for k, pc in enumerate(pcs[:12]):
            a = pc if k == 0 else pc - 1
            s = sym.get(a, [("??", "??")])
            name = short(s[0][0]) if k == 0 else short(s[-1][0])
            if not row or row[-1] != name:
                row.append(name)
        stack_c[" < ".join(row[:8])] += n
    if callers:
        # Where the samples in CALLERS came from: the first frame outside
        # it, with its source line (an inlined call site is its own row).
        cc = collections.Counter()
        n_in = 0
        for n, pcs in stacks:
            fr = frames(pcs)
            if not fr or callers not in fr[0][0]:
                continue
            n_in += n
            k = 0
            while k < len(fr) and callers in fr[k][0]:
                k += 1
            site = "%s %s" % fr[k] if k < len(fr) else "??"
            for extra in fr[k + 1:k + 4]:
                site += "  < " + extra[0]
            cc[site] += n
        print("%d samples in %s, by the frame that called it:" % (n_in, callers))
        for k, n in cc.most_common(top):
            print("  %6d %5.1f%%  %s" % (n, 100.0 * n / max(n_in, 1), k))
        return
    print(header)
    print("samples %d%s" % (n_all, (" (of %d, with %s on the stack)" % (total_n, focus)) if focus else ""))
    print("\nself (where the PC was; inner < the function it was inlined into):")
    for k, n in self_c.most_common(top):
        print("  %6d %5.1f%%  %s" % (n, 100.0 * n / max(n_all, 1), k))
    print("\ntotal (on the stack anywhere, inlined frames included):")
    for k, n in tot_c.most_common(top):
        print("  %6d %5.1f%%  %s" % (n, 100.0 * n / max(n_all, 1), k))
    print("\nhottest stacks (innermost first):")
    for k, n in stack_c.most_common(min(top, 20)):
        print("  %6d %5.1f%%  %s" % (n, 100.0 * n / max(n_all, 1), k))
    if folded:
        fc = collections.Counter()
        for n, pcs in stacks:
            names = [f for f, _ in frames(pcs)]
            fc[";".join(reversed(names))] += n
        with open(folded, "w") as fo:
            for k, n in fc.items():
                fo.write("%s %d\n" % (k, n))


if __name__ == "__main__":
    main()
