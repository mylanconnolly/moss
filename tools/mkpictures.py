#!/usr/bin/env python3
"""Synthetic pages for the picture store (lib/web/picstore.zig), written
into a directory for `webshot` in page mode, which keeps pictures as the
page domain does:

    python3 tools/mkpictures.py zig-out/pictures
    WEBSHOT_PAGE=1 WEBSHOT_VH=1200 WEBSHOT_CACHE=zig-out/pictures/cache \\
      zig build webshot -- file://$PWD/zig-out/pictures/grid.html /tmp/g.ppm 1920 1200

- grid.html: twelve 720x480 photographs drawn 300x200, all in view
  (the board, 2026-12-17: reduced 1:2 then 1:4 with the store not full).
- sized.html: the same without `width` and `height`, sized by CSS only
  after load (the first decode is at the view's size, then cut down).
- long.html: a column of photographs under URLs 300 bytes long, scrolled
  with WEBSHOT_PICTURE_SCROLL=4000,8000,12000 so the store lets go.
- icons.html: two hundred small icons (32x32 pictures) above, then
  large photographs further down: scrolled down with
  WEBSHOT_PICTURE_SCROLL=3600, the photographs must not evict the icons
  one by one (the board let go of 1 KB inline svgs for a megabyte).

Everything here is generated; nothing is taken from any site.
"""
import os
import struct
import sys
import zlib


def png(w, h, seed):
    rows = bytearray()
    for y in range(h):
        rows.append(0)
        for x in range(w):
            rows += bytes(((x * 7 + seed * 40) & 255, (y * 5 + seed * 13) & 255, ((x ^ y) * 3) & 255, 255))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)

    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + chunk(b"IEND", b"")


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "zig-out/pictures"
    os.makedirs(out, exist_ok=True)
    for i in range(12):
        with open(os.path.join(out, "photo%d.png" % i), "wb") as f:
            f.write(png(720, 480, i))
    head = "<!doctype html><meta charset=utf-8><style>body{margin:0} img{margin:4px}</style>"
    grid = "".join('<img src="photo%d.png" width=300 height=200>' % i for i in range(12))
    with open(os.path.join(out, "grid.html"), "w") as f:
        f.write(head + "<div style='width:1240px'>" + grid + "</div>")
    sized = "".join('<img src="photo%d.png" style="width:300px;height:200px">' % i for i in range(12))
    with open(os.path.join(out, "sized.html"), "w") as f:
        f.write(head + "<div style='width:1240px'>" + sized + "</div>")
    q = "&".join("k%d=%s" % (k, "v" * 20) for k in range(12))
    long_ = "".join('<p><img src="photo%d.png?n=%d&%s" width=720 height=480></p>' % (i % 12, i, q) for i in range(60))
    with open(os.path.join(out, "long.html"), "w") as f:
        f.write(head + long_)
    with open(os.path.join(out, "icon.png"), "wb") as f:
        f.write(png(32, 32, 99))
    icons = "".join('<img src="icon.png?i=%d" width=32 height=32>' % i for i in range(200))
    with open(os.path.join(out, "icons.html"), "w") as f:
        f.write(head + "<div style='width:1000px'>" + icons + "</div><div style='height:3000px'></div>" + "".join('<p><img src="photo%d.png?big=%d" width=720 height=480></p>' % (i % 12, i) for i in range(20)))


if __name__ == "__main__":
    main()
