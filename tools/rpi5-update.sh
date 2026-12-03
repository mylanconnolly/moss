#!/bin/sh
# Publish an update for the Raspberry Pi 5 and serve it on this machine.
#
#   tools/rpi5-update.sh            build, publish, serve
#   tools/rpi5-update.sh publish    build and publish only
#   tools/rpi5-update.sh serve      serve what is published
#   tools/rpi5-update.sh keygen     make the key updates are signed by (once)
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
# Signing. With an update key (keygen; kept in ~/.config/moss/update.key,
# or where MOSS_UPDATE_KEY says, never in the repository or on the
# server), every image built here carries the key's public half and
# takes no update that key did not sign, and every manifest published
# here is signed (manifest.sig, beside it). The server is plain HTTP:
# with a key that is enough, since whoever alters the manifest on the
# way cannot sign the result, and every file is checked against the
# manifest. Without a key the images take unsigned updates and say so
# at every step; then anyone on the network path can replace the update.
#
# A system takes signed updates from the first image built with the key
# onwards: one built before the key existed has to take that image once,
# unsigned (or from the card).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/zig-out/update"
DIR="$OUT/rpi5"
PORT="${MOSS_UPDATE_PORT:-8642}"
KEY="${MOSS_UPDATE_KEY:-$HOME/.config/moss/update.key}"
SIGN="$ROOT/zig-out/bin/moss-updatesign"
WHAT="${1:-both}"

fail() { printf 'rpi5-update: %s\n' "$*" >&2; exit 1; }

signer() {
  cd "$ROOT" || fail "cannot enter $ROOT"
  zig build updatesign || fail "the signing tool did not build"
}

keygen() {
  signer
  mkdir -p "$(dirname "$KEY")" && chmod 700 "$(dirname "$KEY")" || fail "cannot make $(dirname "$KEY")"
  PUB="$("$SIGN" keygen "$KEY")" || exit 1
  printf 'the update key is %s (keep it; back it up; never publish it)\n  its public half: %s\nimages built by tools/rpi5-sd.sh and this script now take only updates it signed\n' "$KEY" "$PUB"
}

publish() {
  cd "$ROOT" || fail "cannot enter $ROOT"
  sh tools/fetch-rpi5-dtb.sh || fail "tools/fetch-rpi5-dtb.sh failed"
  COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
  DIRTY=""
  [ -n "$(git status --porcelain 2>/dev/null)" ] && DIRTY="+"
  STAMP="$(date +%s)"
  VERSION="$(date -u +%Y.%m.%d.%H%M)-$COMMIT$DIRTY"
  # With a key: its public half goes into the image, and signs below.
  PUB=""
  if [ -f "$KEY" ]; then
    signer
    PUB="$("$SIGN" public "$KEY")" || fail "the update key $KEY does not read"
  fi
  zig build -Dboard=rpi5 rpi5-boot "-Dbuild-version=$VERSION" "-Dbuild-stamp=$STAMP" ${PUB:+"-Dupdate-key=$PUB"} ||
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
  # The signature is over the manifest's bytes exactly as served. An
  # unsigned manifest never keeps an earlier one's signature beside it.
  rm -f "$DIR/manifest.sig"
  if [ -n "$PUB" ]; then
    "$SIGN" sign "$KEY" "$DIR/manifest.msh.new" > "$DIR/manifest.sig.new" &&
      "$SIGN" verify "$PUB" "$DIR/manifest.msh.new" "$DIR/manifest.sig.new" ||
      fail "the manifest could not be signed; nothing was published"
  fi
  mv "$DIR/manifest.msh.new" "$DIR/manifest.msh" || fail "cannot write the manifest"
  if [ -n "$PUB" ]; then
    mv "$DIR/manifest.sig.new" "$DIR/manifest.sig" || fail "cannot write the signature"
    SIGNED="signed by the update key $(printf %s "$PUB" | cut -c1-16)"
  else
    SIGNED="NOT signed: there is no update key at $KEY (make one: $0 keygen)"
  fi
  printf 'published moss %s for rpi5: kernel8.img, %s bytes\n  sha256 %s\n  %s\n' "$VERSION" "$SIZE" "$SUM" "$SIGNED"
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
  keygen) keygen ;;
  *) fail "usage: $0 [publish|serve|keygen]" ;;
esac
