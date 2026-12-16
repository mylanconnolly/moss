#!/bin/sh
# Regenerate the shaper's expected glyph runs (lib/shape/testdata/expect/)
# with HarfBuzz's hb-shape, the black-box oracle the tests compare with:
# for each run of lib/shape/testdata/runs.txt, each corpus line becomes
# "text<TAB>hb-shape output" (glyph ids, UTF-8 byte clusters, offsets and
# advances in font units). Usage: tools/shape-expect.sh [run-name...]
set -e
cd "$(dirname "$0")/../lib/shape/testdata"
command -v hb-shape >/dev/null || { echo "shape-expect: hb-shape not installed"; exit 1; }
VERSION=$(hb-shape --version | head -1)
FILTER="$*"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p expect
grep -v '^#' runs.txt | while read -r name key script dir corpus lang; do
  [ -z "$name" ] && continue
  if [ -n "$FILTER" ]; then
    want=0; for n in $FILTER; do [ "$n" = "$name" ] && want=1; done
    [ $want = 1 ] || continue
  fi
  shown=$(awk -v k="$key" '$1 == k { print $2 }' fonts.txt)
  # A relative path is the repository's (assets/fonts/...), as the tests read it.
  case "$shown" in /*) font="$shown" ;; *) font="../../../$shown" ;; esac
  if [ ! -f "$font" ]; then echo "shape-expect: $name: $font absent; skipped"; continue; fi
  grep -v '^#' "corpus/$corpus" | grep -v '^$' > "$TMP/text"
  LANGARG=""
  if [ -n "$lang" ]; then LANGARG="--language=${lang#*:}"; fi
  hb-shape --no-glyph-names --utf8-clusters --script="$script" --direction="$dir" $LANGARG --text-file="$TMP/text" "$font" > "$TMP/out"
  {
    echo "# $VERSION: $shown $script $dir ${lang:-}"
    paste "$TMP/text" "$TMP/out"
  } > "expect/$name.txt"
  echo "shape-expect: $name $(wc -l < "$TMP/text") runs"
done
