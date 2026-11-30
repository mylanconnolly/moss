#!/bin/sh
# Put the Raspberry Pi 5 kernel on its SD card: build the boot directory
# (`zig build -Dboard=rpi5 rpi5-boot`), copy it onto the card's FAT
# partition, sync, unmount. The card is found by its volume label, MOSS,
# and mounted through udisks, so the everyday path needs no root.
#
#   tools/rpi5-sd.sh [zig build options...]   build and write the card
#   tools/rpi5-sd.sh --format /dev/sdX        lay a card out (once; erases it)
#
# --format writes one 512 MB FAT32 partition labelled MOSS, with sudo.
# It refuses a device that is not removable, and asks first.
set -e
LABEL=MOSS
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ "$1" = "--format" ]; then
  DEV="$2"
  [ -b "$DEV" ] || { echo "usage: $0 --format /dev/sdX" >&2; exit 2; }
  NAME="$(basename "$DEV")"
  [ "$(cat "/sys/block/$NAME/removable" 2>/dev/null)" = "1" ] || {
    echo "$DEV is not a removable disk; refusing" >&2; exit 1; }
  lsblk -o NAME,SIZE,TRAN,MODEL,FSTYPE,LABEL,MOUNTPOINTS "$DEV"
  printf 'Erase %s and lay it out for moss? Type yes: ' "$DEV"
  read -r answer
  [ "$answer" = "yes" ] || { echo "not touched"; exit 1; }
  for part in "$DEV"?*; do
    [ -b "$part" ] && sudo umount "$part" 2>/dev/null || true
  done
  printf 'label: dos\n,512M,c,*\n' | sudo sfdisk "$DEV"
  sudo partprobe "$DEV" 2>/dev/null || sleep 1
  PART="${DEV}1"
  [ -b "$PART" ] || PART="${DEV}p1"
  sudo mformat -i "$PART" -F -v "$LABEL" ::
  echo "$DEV: one FAT32 partition labelled $LABEL"
  exit 0
fi

cd "$ROOT"
sh tools/fetch-rpi5-dtb.sh
zig build -Dboard=rpi5 rpi5-boot "$@"

PART="$(readlink -f "/dev/disk/by-label/$LABEL" 2>/dev/null || true)"
[ -b "$PART" ] || {
  echo "no partition labelled $LABEL: insert the card (or lay one out with $0 --format /dev/sdX)" >&2
  exit 1
}
DISK="$(lsblk -no PKNAME "$PART")"
[ "$(cat "/sys/block/$DISK/removable" 2>/dev/null)" = "1" ] || {
  echo "$PART is labelled $LABEL but /dev/$DISK is not removable; refusing" >&2; exit 1; }

MNT="$(findmnt -no TARGET "$PART" || true)"
if [ -z "$MNT" ]; then
  udisksctl mount -b "$PART" >/dev/null
  MNT="$(findmnt -no TARGET "$PART")"
fi
cp zig-out/rpi5-boot/* "$MNT/"
sync
udisksctl unmount -b "$PART" >/dev/null
echo "rpi5: $(ls zig-out/rpi5-boot | tr '\n' ' ')-> $PART; unmounted, safe to remove"
