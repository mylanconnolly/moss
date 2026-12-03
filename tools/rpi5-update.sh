#!/bin/sh
# Publish an update for the Raspberry Pi 5 and serve it on this machine.
#
#   tools/rpi5-update.sh            build, publish, serve
#   tools/rpi5-update.sh publish    build and publish only
#   tools/rpi5-update.sh serve      serve what is published
#
# "Publish" is: build the Pi's kernel image stamped with what it is (a
# version and the build's time, which the image carries in
# conf/build.msh), and write beside it the manifest an update is known
# by: zig-out/update/rpi5/manifest.msh, with the image's size and
# SHA-256 and what changed since the last one published (git's commit
# subjects).
#
# On the Pi, once:  update-server http://THIS-MACHINE:8642
# and then:         update
#
# The server is plain HTTP for the local network. What it serves is not
# authenticated yet: the Pi checks each file against the manifest, and
# trusts the manifest as it arrives.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/zig-out/update"
DIR="$OUT/rpi5"
PORT="${MOSS_UPDATE_PORT:-8642}"
WHAT="${1:-both}"

fail() { printf 'rpi5-update: %s\n' "$*" >&2; exit 1; }

publish() {
  cd "$ROOT" || fail "cannot enter $ROOT"
  sh tools/fetch-rpi5-dtb.sh || fail "tools/fetch-rpi5-dtb.sh failed"
  COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
  DIRTY=""
  [ -n "$(git status --porcelain 2>/dev/null)" ] && DIRTY="+"
  STAMP="$(date +%s)"
  VERSION="$(date -u +%Y.%m.%d.%H%M)-$COMMIT$DIRTY"
  zig build -Dboard=rpi5 rpi5-boot "-Dbuild-version=$VERSION" "-Dbuild-stamp=$STAMP" ||
    fail "the build failed; nothing was published"
  IMG="zig-out/rpi5-boot/kernel8.img"
  [ -f "$IMG" ] || fail "the build left no $IMG"

  # What changed: the commits since the one the last manifest was made
  # from, newest first; the last ten when there is no such commit.
  LAST=""
  [ -f "$DIR/manifest.msh" ] && LAST="$(sed -n 's/^  commit: *"\([0-9a-f]*\)".*/\1/p' "$DIR/manifest.msh")"
  if [ -n "$LAST" ] && git cat-file -e "$LAST^{commit}" 2>/dev/null && [ "$LAST" != "$COMMIT" ]; then
    RANGE="$LAST..HEAD"
  else
    RANGE="-10"
  fi
  # Each subject as a string of the manifest: nothing a string would
  # read as more than text.
  CHANGES="$(git log --format=%s $RANGE 2>/dev/null | head -n 20 |
    tr -d '"\\$' | sed 's/^/    "/; s/$/"/')"
  [ -n "$DIRTY" ] && CHANGES="    \"(with changes not yet committed)\"
$CHANGES"

  mkdir -p "$DIR" || fail "cannot make $DIR"
  cp "$IMG" "$DIR/kernel8.img" || fail "cannot copy the image"
  SIZE="$(($(wc -c < "$DIR/kernel8.img")))"
  SUM="$(sha256sum "$DIR/kernel8.img" | cut -d' ' -f1)"
  cat > "$DIR/manifest.msh.new" <<MANIFEST
{
  format: 1
  board: "rpi5"
  version: "$VERSION"
  build: $STAMP
  commit: "$COMMIT"
  changes: [
$CHANGES
  ]
  files: [{ name: "kernel8.img", size: $SIZE, sha256: "$SUM" }]
}
MANIFEST
  mv "$DIR/manifest.msh.new" "$DIR/manifest.msh" || fail "cannot write the manifest"
  printf 'published moss %s for rpi5: kernel8.img, %s bytes\n  sha256 %s\n' "$VERSION" "$SIZE" "$SUM"
}

serve() {
  [ -f "$DIR/manifest.msh" ] || fail "nothing is published yet (run: $0 publish)"
  ADDR="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
  printf 'serving %s on port %s; on the Pi:\n  update-server http://%s:%s\n  update\n(Ctrl-C stops it)\n' \
    "$OUT" "$PORT" "${ADDR:-THIS-MACHINE}" "$PORT"
  exec python3 -m http.server "$PORT" --directory "$OUT"
}

case "$WHAT" in
  publish) publish ;;
  serve) serve ;;
  both) publish && serve ;;
  *) fail "usage: $0 [publish|serve]" ;;
esac
