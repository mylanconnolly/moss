# xorgproto — credit

The keysym names the keyboard layouts and Compose tables are written in
(`adiaeresis`, `Cyrillic_es`, `dead_acute` ...) are turned into Unicode
code points by xorgproto's table (https://gitlab.freedesktop.org/xorg/proto/xorgproto,
release **2026.1**).

## What was taken, from which files

`keysymdef.h`: `include/X11/keysymdef.h` of the release tarball
(`xorgproto-2026.1.tar.xz`), verbatim. `tools/kbdgen.zig` reads each
`#define XK_name value /* U+XXXX ... */` for the name and its code
point, and the dead keysyms' values (0xfe50..0xfe9f), which it maps to
combining marks itself (the marks are Unicode's; the pairing is moss's).
Nothing of it is in moss's sources; what it decides is in
`assets/keyboard/layouts.db`.

## The licence

`COPYING-x11proto`: the tarball's licence file for the X11 protocol
headers, verbatim (Oracle, The Open Group, Digital Equipment
Corporation and others). `keysymdef.h` carries its own notice in its
header (Digital Equipment Corporation, The Open Group), kept as the
file is kept whole.

## Where it lives in moss

`tools/kbdgen.zig` (its header points here) and the database it writes,
`assets/keyboard/layouts.db`, whose notices ship as
`assets/licenses/xorgproto.txt`.
