#!/usr/bin/env python3
"""Statistics on raw hardware-generator output captured from a serial log.

`start rng200-dump` on a Raspberry Pi 5 prints 256 KB of the RNG200's raw
output as `rng200-raw: <64 hex digits>` log lines (user/rng200.zig).
Capture the serial port to a file, once per boot, and run:

    tools/rngstat.py boot1.log boot2.log

Per capture: bit and per-bit-position bias, byte chi-square, a
most-common-value min-entropy estimate, serial correlation, bit runs,
compressibility, repeated words. Across captures: shared prefix, shared
8-byte sequences, and the fraction of bits that differ. These catch a
broken, stuck, biased or repeating source. They are not a full battery
(dieharder, NIST STS) and cannot show a source is good.
"""
import sys, re, math, zlib, bz2, lzma, collections
def load(path):
    out = bytearray()
    for line in open(path, 'rb'):
        m = re.search(rb'rng200-raw: ([0-9a-f]{64})\s*$', line)
        if m: out += bytes.fromhex(m.group(1).decode())
    return bytes(out)
def report(name, d):
    n = len(d); bits = n * 8
    print(f"== {name}: {n} bytes")
    ones = sum(bin(b).count('1') for b in d)
    z = (ones - bits/2) / math.sqrt(bits/4)
    print(f"  monobit: ones fraction {ones/bits:.6f}  (z = {z:+.2f}; |z| < 3 expected)")
    for i in range(8):
        c = sum((b >> i) & 1 for b in d); zi = (c - n/2) / math.sqrt(n/4)
        flag = '' if abs(zi) < 3.5 else '  <-- outlier'
        print(f"  bit {i}: ones {c/n:.5f} (z = {zi:+.2f}){flag}")
    cnt = collections.Counter(d); exp = n / 256
    chi = sum((cnt.get(v, 0) - exp) ** 2 / exp for v in range(256))
    zc = (chi - 255) / math.sqrt(2 * 255)
    print(f"  byte chi-square: {chi:.1f} on 255 df (z = {zc:+.2f}; |z| < 3 expected); min count {min(cnt.get(v,0) for v in range(256))}, max {max(cnt.values())}, expected {exp:.0f}")
    pmax = max(cnt.values()) / n
    # 99% upper bound on the most common value's probability (800-90B 6.3.1)
    pu = min(1.0, pmax + 2.576 * math.sqrt(pmax * (1 - pmax) / (n - 1)))
    print(f"  most-common-value min-entropy estimate: {-math.log2(pu):.3f} bits/byte (8 is ideal; the driver's health tests assume only 4)")
    ent = -sum(c / n * math.log2(c / n) for c in cnt.values())
    print(f"  Shannon entropy: {ent:.5f} bits/byte")
    mean = sum(d) / n
    num = sum((d[i] - mean) * (d[i + 1] - mean) for i in range(n - 1)); den = sum((b - mean) ** 2 for b in d)
    r = num / den
    print(f"  serial correlation (lag 1): {r:+.5f} (z = {r * math.sqrt(n):+.2f})")
    for lag in (2, 4, 8, 32):
        num = sum((d[i] - mean) * (d[i + lag] - mean) for i in range(n - lag))
        print(f"  correlation lag {lag}: {num/den:+.5f} (z = {num/den*math.sqrt(n):+.2f})")
    # runs of bits
    bs = ''.join(f'{b:08b}' for b in d)
    runs = 1 + sum(1 for i in range(1, len(bs)) if bs[i] != bs[i - 1])
    pi = ones / bits; expr = 2 * bits * pi * (1 - pi) + 1
    zr = (runs - expr) / (2 * math.sqrt(bits) * pi * (1 - pi))
    longest = max(len(x) for x in re.findall(r'0+|1+', bs))
    print(f"  bit runs: {runs} (expected {expr:.0f}, z = {zr:+.2f}); longest run {longest} bits (about {math.log2(bits):.0f} expected)")
    for nm, f in (('zlib', lambda x: zlib.compress(x, 9)), ('bz2', lambda x: bz2.compress(x, 9)), ('lzma', lzma.compress)):
        print(f"  {nm}: {len(f(d))/n:.4f} of original size (>= 1.0 means incompressible)")
    words = [d[i:i + 4] for i in range(0, n - 3, 4)]
    wc = collections.Counter(words); dup = sum(c - 1 for c in wc.values() if c > 1)
    expdup = len(words) ** 2 / 2 / 2 ** 32
    print(f"  32-bit words: {len(words)}, repeated {dup} (birthday expectation {expdup:.2f}); all-zero {wc.get(bytes(4),0)}, all-ones {wc.get(b'\xff'*4,0)}")
    w8 = collections.Counter(d[i:i + 8] for i in range(0, n - 7, 8))
    print(f"  64-bit blocks repeated: {sum(c - 1 for c in w8.values() if c > 1)} (0 expected)")
datas = [(p, load(p)) for p in sys.argv[1:]]
for p, d in datas: report(p.split('/')[-1], d)
if len(datas) > 1:
    print("== across captures")
    for i in range(len(datas)):
        for j in range(i + 1, len(datas)):
            a, b = datas[i][1], datas[j][1]
            sa = {a[k:k + 8] for k in range(len(a) - 7)}
            common = sum(1 for k in range(len(b) - 7) if b[k:k + 8] in sa)
            same_prefix = 0
            while same_prefix < min(len(a), len(b)) and a[same_prefix] == b[same_prefix]: same_prefix += 1
            x = sum(bin(p ^ q).count('1') for p, q in zip(a, b)) / (8 * min(len(a), len(b)))
            print(f"  {datas[i][0].split('/')[-1]} vs {datas[j][0].split('/')[-1]}: common prefix {same_prefix} bytes; shared 8-byte sequences {common} (0 expected); bits differing position-for-position {x:.5f} (0.5 expected)")
