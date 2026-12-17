#!/bin/sh
# Fetch WPT at a pinned commit (ignored by git, like test262 and the
# Acid tests: fetched, never vendored). Two parts, both by default:
#
#   tools/fetch-wpt.sh [reftests] [testharness]
#
# reftests: the tests listed in tools/testdata/web/wpt-reftests.txt into
# tools/testdata/wpt, each test beside the reference its `rel=match` names
# and the stylesheets and pictures it links (one level, relative paths;
# `../reference/` lands under tools/testdata/wpt/reference/).
#
# testharness: the script tests `zig build wpt` runs (tools/wpt.zig) —
# a sparse, shallow checkout of the directories in TH_DIRS, with
# `resources/` (testharness.js) and `common/`, at the repository's own
# paths under tools/testdata/wpt-th, so `/resources/testharness.js`
# resolves as a WPT server would serve it. Only the listed paths are
# downloaded (git's sparse checkout over a blobless fetch of PIN).
#
# To move the pin, change PIN and re-run.
set -e
PIN=bdadba91cf68adbfe90eaf264117218d02a3d94b
HERE="$(dirname "$0")"

# The directories tools/wpt.zig runs, with what they load.
TH_DIRS="resources common
dom/nodes dom/events dom/ranges dom/collections dom/lists
custom-elements shadow-dom
html/semantics/scripting-1/the-script-element
html/semantics/scripting-1/the-template-element
html/webappapis/timers html/webappapis/microtask-queuing
html/dom/elements/global-attributes
domparsing"
# The support files outside those that their tests load.
TH_FILES="html/resources/common.js dom/common.js dom/constants.js
wai-aria/scripts/aria-utils.js"

reftests() {
LIST="$HERE/testdata/web/wpt-reftests.txt"
DIR="$HERE/testdata/wpt"
RAW="https://raw.githubusercontent.com/web-platform-tests/wpt/$PIN/css"
if [ -f "$DIR/PIN" ] && [ "$(cat "$DIR/PIN")" = "$PIN" ] && [ "$(cat "$DIR/LIST.sum" 2>/dev/null)" = "$(cksum < "$LIST")" ]; then
  echo "wpt: at $PIN"; return 0
fi
rm -rf "$DIR"
mkdir -p "$DIR"
# fetch PATH (relative to css/): skip what is already there
fetch() {
  p="$1"
  # normalise a/../b
  p=$(printf '%s' "$p" | awk -F/ '{n=0; for(i=1;i<=NF;i++){ if($i=="..") n--; else if($i!="." && $i!="") { parts[n]=$i; n++ } } out=""; for(i=0;i<n;i++) out=out (i?"/":"") parts[i]; print out}')
  [ -f "$DIR/$p" ] && return 0
  mkdir -p "$DIR/$(dirname "$p")"
  curl -fsS -o "$DIR/$p" "$RAW/$p" || { echo "wpt: missing $p"; rm -f "$DIR/$p"; return 0; }
  # what it links, relative (absolute /fonts/ and /css/ paths are not fetched: the Ahem face is built in)
  d=$(dirname "$p")
  for ref in $( { grep -E 'rel="?(match|stylesheet)"?' "$DIR/$p" | grep -oE 'href="?[^" >]*' | sed 's/^href="\{0,1\}//'; grep -oE 'src="?[^" >]*\.(png|jpg|gif|css)' "$DIR/$p" | sed 's/^src="\{0,1\}//'; } | sort -u); do
    case "$ref" in /*|http*|data:*) continue;; esac
    fetch "$d/$ref"
  done
}
grep -v '^#' "$LIST" | grep -v '^$' | while read -r t; do fetch "$t"; done
echo "$PIN" > "$DIR/PIN"
cksum < "$LIST" > "$DIR/LIST.sum"
echo "wpt: fetched $PIN ($(find "$DIR" -name '*.html' -o -name '*.xht' | wc -l | tr -d ' ') files)"
}

testharness() {
DIR="$HERE/testdata/wpt-th"
SUM=$(printf '%s %s' "$TH_DIRS" "$TH_FILES" | cksum)
if [ -f "$DIR/PIN" ] && [ "$(cat "$DIR/PIN")" = "$PIN" ] && [ "$(cat "$DIR/DIRS.sum" 2>/dev/null)" = "$SUM" ]; then
  echo "wpt-th: at $PIN"; return 0
fi
rm -rf "$DIR"
mkdir -p "$DIR"
(
  cd "$DIR"
  git init -q
  git remote add origin https://github.com/web-platform-tests/wpt.git
  git config core.sparseCheckout true
  # shellcheck disable=SC2086
  git sparse-checkout set --no-cone $(for d in $TH_DIRS; do printf '/%s/ ' "$d"; done) $(for f in $TH_FILES; do printf '/%s ' "$f"; done)
  git fetch -q --depth 1 --filter=blob:none origin "$PIN"
  git -c advice.detachedHead=false checkout -q FETCH_HEAD
  rm -rf .git
)
echo "$PIN" > "$DIR/PIN"
echo "$SUM" > "$DIR/DIRS.sum"
echo "wpt-th: fetched $PIN ($(find "$DIR" -type f | wc -l | tr -d ' ') files, $(du -sh "$DIR" | cut -f1))"
}

if [ $# -eq 0 ]; then set -- reftests testharness; fi
for part in "$@"; do
  case "$part" in
    reftests) reftests ;;
    testharness) testharness ;;
    *) echo "fetch-wpt: unknown part $part (reftests, testharness)"; exit 2 ;;
  esac
done
