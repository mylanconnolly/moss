# libX11 — credit

The dead key and Compose key sequences the seat's keyboard service knows
are libX11's Compose tables (https://gitlab.freedesktop.org/xorg/lib/libx11,
release **1.8.14**).

## What was taken, from which files

Verbatim, copied from the machine's installed `/usr/share/X11/locale`,
as libX11 1.8.14 installs it:

- `Compose.en_US.UTF-8`: `en_US.UTF-8/Compose`, the table every UTF-8
  locale of libX11 includes.
- `Compose.am_ET.UTF-8`: `am_ET.UTF-8/Compose`, Amharic's vowel dead
  keys (the `et` layout's).

`tools/kbdgen.zig` takes every sequence of up to four keys that makes
one character (4668 of them) into `assets/keyboard/layouts.db`;
sequences that make a string of several characters, or name a key it
cannot type, are left out.

## The licence

`COPYING`: libX11's, verbatim, from its release tarball
(`libX11-1.8.14.tar.xz`): the X.Org MIT-style notices of its copyright
holders.

## Where it lives in moss

`tools/kbdgen.zig` (its header points here), `assets/keyboard/layouts.db`
(read by keysvc through `lib/keymap.zig`'s `Compose`), whose notices
ship as `assets/licenses/libX11.txt`.
