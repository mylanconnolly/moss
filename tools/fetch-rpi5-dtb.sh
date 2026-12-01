#!/bin/sh
# Fetch the Raspberry Pi 5's devicetree blob (raspberrypi/firmware, the
# file the Pi's bootloader loads beside the kernel and hands to it) at a
# pinned commit into tools/testdata/rpi5 (ignored by git: fetched, never
# vendored). `zig build -Dboard=rpi5 rpi5-boot` copies it into the boot
# directory it assembles. To move the pin, change PIN and SHA256 here
# and re-run.
set -e
PIN=46c2fa49622d28b4d48f2c536f9693831b824f8f
SHA256=6c868770e2674957f1e0757c3d442c32388139c576e3eab7dd39ddc8767f1ef5
DIR="$(dirname "$0")/testdata/rpi5"
if [ -f "$DIR/PIN" ] && [ "$(cat "$DIR/PIN")" = "$PIN" ]; then
  echo "rpi5 dtb: at $PIN"; exit 0
fi
rm -rf "$DIR"
mkdir -p "$DIR"
curl -fsS -o "$DIR/bcm2712-rpi-5-b.dtb" "https://raw.githubusercontent.com/raspberrypi/firmware/$PIN/boot/bcm2712-rpi-5-b.dtb"
echo "$SHA256  $DIR/bcm2712-rpi-5-b.dtb" | sha256sum --check --quiet
echo "$PIN" > "$DIR/PIN"
echo "rpi5 dtb: fetched $PIN"
