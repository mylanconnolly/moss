#!/usr/bin/env python3
"""Distil a compiled IANA time zone database into assets/locale/tz.db.

    python3 tools/tz-project.py [/usr/share/zoneinfo]

A manual refresh, like tools/cldr-fetch.sh: the gate reads the file
this writes and never the machine's database. It also writes the host
tests' copy (shared/testdata/tz.db, the same bytes) and the fixture the
tests compare against (shared/testdata/tz-fixture.txt): what Python's
own zoneinfo says of the same database, an implementation that shares
no code with shared/tz.zig.

The zones are the ones zone1970.tab lists (one for each region whose
clocks have agreed since 1970), and UTC. Changes before 1970 are left
out: nothing in the system is older. The format is in shared/tz.zig.
"""
import struct, sys, os, datetime, zoneinfo

src = sys.argv[1] if len(sys.argv) > 1 else "/usr/share/zoneinfo"
version = open(os.path.join(src, "tzdata.zi")).readline().split()[-1]
names = ["UTC"]
for line in open(os.path.join(src, "zone1970.tab")):
    if line.startswith("#") or not line.strip():
        continue
    names.append(line.split("\t")[2].strip())
names = sorted(set(names))


def read(name):
    d = open(os.path.join(src, name), "rb").read()
    assert d[:4] == b"TZif" and d[4:5] >= b"2", name
    isut, isstd, leap, timecnt, typecnt, charcnt = struct.unpack(">6I", d[20:44])
    at = 44 + timecnt * 4 + timecnt + typecnt * 6 + charcnt + leap * 8 + isstd + isut
    assert d[at:at + 4] == b"TZif"
    isut, isstd, leap, timecnt, typecnt, charcnt = struct.unpack(">6I", d[at + 20:at + 44])
    at += 44
    times = struct.unpack(">%dq" % timecnt, d[at:at + timecnt * 8]); at += timecnt * 8
    idx = list(d[at:at + timecnt]); at += timecnt
    types = [struct.unpack(">iBB", d[at + i * 6:at + i * 6 + 6]) for i in range(typecnt)]; at += typecnt * 6
    chars = d[at:at + charcnt]; at += charcnt + leap * 12 + isstd + isut
    assert d[at:at + 1] == b"\n"
    rule = d[at + 1:d.index(b"\n", at + 1)]
    kinds = [(off, dst, chars[ab:chars.index(b"\0", ab)]) for off, dst, ab in types]
    # The kind in force at 1970, and the changes from then on.
    first = 0
    if timecnt:
        # Before the first change the file's first kind holds (RFC 9636).
        first = 0
        for t, i in zip(times, idx):
            if t < 0:
                first = i
    changes = [(t, i) for t, i in zip(times, idx) if t >= 0]
    return kinds, first, changes, rule


zones = {n: read(n) for n in names}
body = bytearray()
offsets = {}
for n in names:
    kinds, first, changes, rule = zones[n]
    offsets[n] = len(body)
    body += struct.pack("<B", len(kinds))
    for off, dst, ab in kinds:
        body += struct.pack("<iBB", off, dst, len(ab)) + ab
    body += struct.pack("<BI", first, len(changes))
    for t, i in changes:
        body += struct.pack("<qB", t, i)
    body += struct.pack("<H", len(rule)) + rule
head = bytearray(b"MOSSTZ1\n") + struct.pack("<H", len(version)) + version.encode() + struct.pack("<I", len(names))
index_len = sum(2 + len(n) + 4 for n in names)
base = len(head) + index_len
for n in names:
    head += struct.pack("<H", len(n)) + n.encode() + struct.pack("<I", base + offsets[n])
blob = bytes(head + body)
for path in ("assets/locale/tz.db", "shared/testdata/tz.db"):
    open(path, "wb").write(blob)

# The fixture: either side of a sample of each zone's changes, and
# either side of the turns the rule makes in years the file does not
# reach, with the seasons of a few years between.
lines = []
def say(name, z, t):
    dt = datetime.datetime.fromtimestamp(t, tz=z)
    lines.append("%s %d %d %d %s" % (name, t, dt.utcoffset().total_seconds(), 1 if dt.dst() else 0, dt.tzname()))
day = 86400
for n in names:
    z = zoneinfo.ZoneInfo(n)
    kinds, first, changes, rule = zones[n]
    step = max(1, len(changes) // 12)
    for t, _ in changes[::step] + changes[-2:]:
        say(n, z, t - 1); say(n, z, t)
    for year in (1975, 1999, 2026, 2040, 2075):
        for month in (1, 4, 7, 10):
            say(n, z, int(datetime.datetime(year, month, 15, 12, tzinfo=datetime.timezone.utc).timestamp()))
    for year in (2045, 2070):
        t = int(datetime.datetime(year, 1, 1, tzinfo=datetime.timezone.utc).timestamp())
        prev = datetime.datetime.fromtimestamp(t, tz=z).utcoffset()
        for d in range(366):
            now = datetime.datetime.fromtimestamp(t + (d + 1) * day, tz=z).utcoffset()
            if now != prev:
                lo, hi = t + d * day, t + (d + 1) * day
                while hi - lo > 1:
                    mid = (lo + hi) // 2
                    if datetime.datetime.fromtimestamp(mid, tz=z).utcoffset() == prev: lo = mid
                    else: hi = mid
                say(n, z, lo); say(n, z, hi)
                prev = now
open("shared/testdata/tz-fixture.txt", "w").write("\n".join(lines) + "\n")
print("tz: %s, %d zones, %d bytes; fixture %d lines" % (version, len(names), len(blob), len(lines)))
