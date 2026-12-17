# xkeyboard-config — credit

The keyboard layouts the seat's keyboard service types with are
xkeyboard-config's (https://gitlab.freedesktop.org/xkeyboard-config/xkeyboard-config,
release **2.49**), read by `tools/kbdgen.zig` into
`assets/keyboard/layouts.db` (committed; the build never reads this
folder or the machine's `/usr/share`).

## What was taken, from which files

`symbols/`: these symbol files, verbatim, copied from the machine's
installed `/usr/share/X11/xkb/symbols` of release 2.49 (the same files
as the release tarball's `symbols/`):

    am ara cz de dk es et fi fr gb ge gr il in ir it latin nbsp no pk
    pl pt ru rupeesign se th tr us

From them the generator takes, for these layouts (file and variant):
`us`, `us(intl)`, `gb`, `de`, `fr`, `es`, `it`, `pt`, `se`, `no`, `dk`,
`fi`, `pl`, `cz`, `tr`, `us(dvorak)`, `us(colemak)`, `gr`, `ru`, `il`,
`ara`, `ir`, `pk`, `am`, `ge`, `th`, `in(deva)`, `in(ben_inscript)`,
`in(guj)`, `in(guru)`, `in(kan)`, `in(mal)`, `in(ori)`, `in(tam)`,
`in(tel)`, `et` (and what they include: `latin`, `nbsp`,
`rupeesign`): levels 1 to 4 of group 1 of each key on the main block,
the key's xkb type (for Caps Lock), its dead keys, each layout's name,
and whether it includes `level3(...)`. The indicator's labels are
moss's. The ISO key's and the space bar's symbols under every layout
are `pc`'s (`symbols/pc`, consulted, not copied: two keys, written in
`tools/kbdgen.zig`).

## The licence

`COPYING` is xkeyboard-config's, verbatim, from its release tarball
(`xkeyboard-config-2.49.tar.bz2`): the MIT/X11 and HPND-style notices of
its many copyright holders. Several symbol files carry their own
notices in their headers (`fr`: Nicolas Mailhot, René Cougnenc, Guylhem
Aznar; `ir`: Erdal Ronahî, licensed under MIT/X11 by the author's
permission; `us`, `de`, `latin` and others); they are kept, as the
files are kept whole.

## Where it lives in moss

- `tools/kbdgen.zig`: the generator (its header points here).
- `assets/keyboard/layouts.db`: the generated database, shipped in the
  boot archive and read by keysvc (`user/keysvc.zig`) through
  `lib/keymap.zig`'s `Db`; its notices ship beside it as
  `assets/licenses/xkeyboard-config.txt`.
- `lib/testdata/keyboard-golden.txt`: every key's levels, as the
  generator read them, for the host tests.

Korean and Japanese layouts need an input method (stage 2 of the input
arc) and are not taken.
