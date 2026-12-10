# Phosphor Regular subset

Unmodified source SVGs from [phosphor-icons/core](https://github.com/phosphor-icons/core),
revision `2b75f3ad12b420c9504ef05df8d2564a28f8500e`, directory `raw/regular/`.
Copyright Phosphor Icons; MIT license in [LICENSE](LICENSE). The same license
is included in the boot archive at `assets/licenses/phosphor.txt`.

The browser's chrome added `caret-left`, `caret-right`, `arrow-right`, `plus`,
`bookmark-simple`, `bookmarks-simple`, `magnifying-glass`,
`magnifying-glass-minus`, `magnifying-glass-plus` and `info` from the same
revision (2026-09-18).

The applications of 2026-12-10 added `calendar-blank`, `calculator`,
`users`, `hard-drives` and `shield-check`, and four older ones were
given icons of their own in place of borrowed ones: `image`
(Pictures), `question` (Help), `globe` (Web) and `note-pencil`
(Editor). The same revision, fetched from
`raw.githubusercontent.com/phosphor-icons/core/<revision>/raw/regular/`.
They brought three things the compiler had not met: the `S` path
command, a `polygon`, and in `calculator` a rectangle with square
corners and one turned a quarter (`translate(256) rotate(90)`), the
only transform it understands.

Moss keeps its semantic names (`settings`, `refresh`, etc.) and also accepts
the upstream names. `lib/ui/icons.zig` records the mapping. The regular weight
uses rounded 16-unit strokes on a 256-unit viewBox.

`lib/ui/iconpath.zig` compiles these SVGs into line segments during the normal
Zig build. Circular arcs and cubic curves are flattened to 0.125 source-unit
tolerance (less than 0.1 pixel at a 192px output size). There is no runtime SVG
parser, network fetch, external converter, or additional asset service.
The decoder deliberately supports only the geometry this pinned subset uses;
unsupported elements/commands fail at compile time. To update an icon, replace
its source from a pinned upstream revision, update this provenance, and run
`zig build test` and the GUI gate, including visual inspection at 1x/1.5x/3x.
