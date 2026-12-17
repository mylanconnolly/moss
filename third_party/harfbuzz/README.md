# HarfBuzz — credit

moss's text shaper (`lib/shape.zig`, `lib/shape/`) is its own code, but
it owes HarfBuzz (https://harfbuzz.github.io, release **12.3.2**) in
three ways, and this directory is where that debt is written down.

## What was taken from its source

`lib/shape/use.zig`, `additional()`: about a dozen Universal Shaping
Engine category overrides, the values Unicode's own properties do not
give — Tibetan's head marks, a-chung, vowel signs, rnam bcad and the
two signs U+0F86/U+0F87, and the generic bases and "other" characters
(U+25CC, U+2015, U+2022, U+25FB–U+25FE). They were read from
HarfBuzz's generated table `src/hb-ot-shaper-use-table.hh`, which
`src/gen-use-table.py` builds from Microsoft's USE data in
`src/ms-use/` (`IndicSyllabicCategory-Additional.txt`,
`IndicPositionalCategory-Additional.txt`).

The values are data, re-expressed in moss's own category names; no
HarfBuzz code was copied. They are still theirs, so both licences are
kept here verbatim:

- `COPYING` — HarfBuzz's licence ("Old MIT") and copyright holders.
- `COPYING.ms-use` — the licence of Microsoft's USE data (MIT,
  Copyright (c) Microsoft Corporation).

## What its behaviour taught

HarfBuzz's `hb-shape` is the oracle the shaper is measured against:
`lib/shape/testdata/expect/` is its output for every corpus line, made
by `tools/shape-expect.sh`, and the unit test counts exact agreement.
The shaper's model of a run (glyphs in visual order, clusters, offsets
and advances in font units) is HarfBuzz's, chosen so the two compare.
Where a comment in `lib/shape/` says "as HarfBuzz", the behaviour was
matched from its output.

## The rule this follows

Anything moss takes from another project's source — code, tables,
constants, test data — is credited: a directory here with the
project's licence text and a README saying exactly what was taken and
where it lives in moss, and a comment at the site pointing back.
Matching a program's observable behaviour needs no licence, but the
project is still named where it was the reference.
