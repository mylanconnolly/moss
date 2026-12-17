#!/bin/sh
# Capture the Pi's serial console (the debug probe's UART) to a file.
# Read only: nothing is ever written to the board. One file per start,
# under zig-out/pi-serial/, and `latest.log` names the newest.
#   tools/pi-serial.sh [device]
set -eu
dev=${1:-$(ls /dev/serial/by-id/usb-Raspberry_Pi_Debug_Probe*-if01 2>/dev/null | head -1)}
[ -n "$dev" ] && [ -r "$dev" ] || { echo "pi-serial: no readable probe UART (${dev:-none found})" >&2; exit 1; }
out=zig-out/pi-serial
mkdir -p "$out"
f="$out/$(date +%Y%m%d-%H%M%S).log"
ln -sfn "$(basename "$f")" "$out/latest.log"
stty -F "$dev" 115200 raw -echo -hupcl
echo "pi-serial: $dev -> $f" >&2
exec cat "$dev" > "$f"
