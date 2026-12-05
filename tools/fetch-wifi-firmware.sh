#!/bin/sh
# Fetch the firmware the Raspberry Pi 5's Wi-Fi chip (CYW43455) is
# loaded with at every start, at a pinned linux-firmware tag, into
# firmware/cypress/ (ignored by git: fetched, never vendored). It is
# Cypress's, under its own licence (fetched beside it as LICENCE): free
# to pass on unchanged, not open source. Three files:
#   43455.bin   the chip's program
#   43455.clm   its regulatory table
#   43455.txt   the board's settings (the Pi 5 uses the Pi 4's)
# Each is checked against the digest below; to move the pin, change PIN
# and the digests and re-run.
set -e
PIN=20251111
HERE="$(dirname "$0")"
DIR="$HERE/../firmware/cypress"
RAW="https://gitlab.com/kernel-firmware/linux-firmware/-/raw/$PIN"
if [ -f "$DIR/PIN" ] && [ "$(cat "$DIR/PIN")" = "$PIN" ]; then
  echo "wifi firmware: at $PIN"; exit 0
fi
rm -rf "$DIR"
mkdir -p "$DIR"
get() { # NAME PATH SHA256
  curl -fsS -o "$DIR/$1" "$RAW/$2"
  got=$(sha256sum "$DIR/$1" | cut -d' ' -f1)
  if [ "$got" != "$3" ]; then
    echo "wifi firmware: $1 is not the file pinned ($got)"; rm -rf "$DIR"; exit 1
  fi
}
get 43455.bin cypress/cyfmac43455-sdio.bin d408faa9d0d5b1a2f9912dcea53ab0be48217288e398406d117f0edafe7c3edd
get 43455.clm cypress/cyfmac43455-sdio.clm_blob 15f50a27020b263d1bea215c8f68d0550d912932d1d9ef19ffd59f18d82dd460
get 43455.txt "brcm/brcmfmac43455-sdio.raspberrypi,4-model-b.txt" edb6f4e4fb19e18940004124feb4ffe160d72fc607243a07a4480338a28b2748
get LICENCE LICENCE.cypress ae0db6cc4db33941148df0f67de53e76a77b1b5a46b3165edb7040aa2750015f
echo "$PIN" > "$DIR/PIN"
echo "wifi firmware: fetched $PIN into firmware/cypress/"
