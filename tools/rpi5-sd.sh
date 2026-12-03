#!/bin/sh
# Put the Raspberry Pi 5 kernel on its SD card: build the boot directory
# (`zig build -Dboard=rpi5 rpi5-boot`), copy it onto the card's FAT
# partition, verify the copy, sync, unmount. The card is found by its
# volume label, MOSS, and mounted through udisks, so the everyday path
# needs no root.
#
#   tools/rpi5-sd.sh [zig build options...]   build and write the card
#   tools/rpi5-sd.sh --format /dev/sdX        lay a card out (once; erases it)
#
# --format writes a GUID partition table (GPT) with two partitions, with
# sudo: a 512 MB FAT32 boot partition labelled MOSS, which the Pi's
# bootloader reads, and a 4 GB partition of moss's own type for the
# system's volume (left blank: moss formats it). It refuses a device
# that is not removable, and asks first.
#
# The last thing printed is the verdict, in one of two unmistakable
# forms: a green "CARD WRITTEN" block with the kernel's size (the
# bootloader prints the same number as "Read kernel8.img bytes N", so a
# boot can be matched to a build), or a red "CARD NOT WRITTEN" block
# saying which step failed. Colour is dropped when the output is not a
# terminal or NO_COLOR is set; the words are the same.
LABEL=MOSS
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  RED="$(printf '\033[1;31m')"; GREEN="$(printf '\033[1;32m')"
  YELLOW="$(printf '\033[1;33m')"; BLUE="$(printf '\033[1;34m')"
  DIM="$(printf '\033[2m')"; OFF="$(printf '\033[0m')"
else
  RED=; GREEN=; YELLOW=; BLUE=; DIM=; OFF=
fi

step() { printf '%s==>%s %s\n' "$BLUE" "$OFF" "$1"; }
note() { printf '    %s%s%s\n' "$DIM" "$1" "$OFF"; }
warn() { printf '%swarning:%s %s\n' "$YELLOW" "$OFF" "$1"; }

# What is being attempted, for the failure report.
WHAT="starting"
DONE=0
fail() {
  printf '\n%s============================================================%s\n' "$RED" "$OFF"
  printf '%s  CARD NOT WRITTEN%s\n' "$RED" "$OFF"
  printf '%s  failed while: %s%s\n' "$RED" "$WHAT" "$OFF"
  [ -n "$1" ] && printf '%s  %s%s\n' "$RED" "$1" "$OFF"
  printf '%s============================================================%s\n' "$RED" "$OFF"
  DONE=1
  exit 1
}
# Anything that ends the script without a verdict is a failure too.
trap '[ "$DONE" = 1 ] || fail "the script stopped unexpectedly (see the output above)"' EXIT

if [ "$1" = "--format" ]; then
  DEV="$2"
  WHAT="checking the device to format"
  [ -b "$DEV" ] || fail "usage: $0 --format /dev/sdX"
  NAME="$(basename "$DEV")"
  [ "$(cat "/sys/block/$NAME/removable" 2>/dev/null)" = "1" ] ||
    fail "$DEV is not a removable disk; refusing to erase it"
  lsblk -o NAME,SIZE,TRAN,MODEL,FSTYPE,LABEL,MOUNTPOINTS "$DEV"
  printf '%sErase %s and lay it out for moss?%s Type yes: ' "$YELLOW" "$DEV" "$OFF"
  read -r answer
  [ "$answer" = "yes" ] || fail "not confirmed; $DEV was not touched"
  WHAT="unmounting $DEV"
  for part in "$DEV"?*; do
    [ -b "$part" ] && sudo umount "$part" 2>/dev/null
  done
  WHAT="partitioning $DEV"
  step "a GPT on $DEV: 512 MB boot (FAT32), 4 GB moss"
  # The second type is moss's own (lib/parttable.zig, type_moss).
  printf 'label: gpt\n,512M,U,\n,4G,59737B65-A8FA-4EC0-A6D9-E521D6DAAD3C\n' |
    sudo sfdisk --wipe always "$DEV" || fail "sfdisk failed (is the card smaller than 5 GB?)"
  sudo sfdisk --part-label "$DEV" 1 boot >/dev/null && sudo sfdisk --part-label "$DEV" 2 moss >/dev/null ||
    fail "naming the partitions failed"
  sudo partprobe "$DEV" 2>/dev/null || sleep 1
  PART="${DEV}1"
  [ -b "$PART" ] || PART="${DEV}p1"
  WHAT="formatting $PART"
  sudo mformat -i "$PART" -F -v "$LABEL" :: || fail "mformat failed"
  # An old volume's first blocks must not look like one to moss.
  MOSSPART="${DEV}2"
  [ -b "$MOSSPART" ] || MOSSPART="${DEV}p2"
  WHAT="blanking the start of $MOSSPART"
  sudo dd if=/dev/zero of="$MOSSPART" bs=1M count=8 status=none || fail "could not blank $MOSSPART"
  DONE=1
  printf '\n%s  CARD LAID OUT%s  %s: a boot partition labelled %s and a blank moss partition\n' "$GREEN" "$OFF" "$DEV" "$LABEL"
  printf '  now run %s to put a kernel on it\n' "$0"
  exit 0
fi

cd "$ROOT" || fail "cannot enter $ROOT"

# The card first: no point building for a card that is not there.
WHAT="looking for the card"
step "looking for a partition labelled $LABEL"
PART="$(readlink -f "/dev/disk/by-label/$LABEL" 2>/dev/null)"
[ -b "$PART" ] || fail "no partition labelled $LABEL: is the SD card inserted in this machine? (a new card: $0 --format /dev/sdX)"
DISK="$(lsblk -no PKNAME "$PART")"
[ "$(cat "/sys/block/$DISK/removable" 2>/dev/null)" = "1" ] ||
  fail "$PART is labelled $LABEL but /dev/$DISK is not removable; refusing to write to it"
note "$PART on /dev/$DISK ($(lsblk -dno SIZE,MODEL "/dev/$DISK" | tr -s ' '))"

WHAT="fetching the Pi 5 devicetree blob"
step "devicetree blob"
sh tools/fetch-rpi5-dtb.sh || fail "tools/fetch-rpi5-dtb.sh failed"

WHAT="building the kernel (zig build -Dboard=rpi5 rpi5-boot)"
step "building the Pi 5 boot directory"
# Stamped with what it is (conf/build.msh in the image): an update is
# compared with this.
COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
[ -n "$(git status --porcelain 2>/dev/null)" ] && COMMIT="$COMMIT+"
# With an update key on this machine (tools/rpi5-update.sh keygen), the
# image carries its public half and takes only updates it signed;
# without one the image takes unsigned updates, and says so.
UPDATE_KEY="${MOSS_UPDATE_KEY:-$HOME/.config/moss/update.key}"
UPDATE_PUB=""
if [ -f "$UPDATE_KEY" ]; then
  zig build updatesign || fail "the signing tool did not build"
  UPDATE_PUB="$(zig-out/bin/moss-updatesign public "$UPDATE_KEY")" || fail "the update key $UPDATE_KEY does not read"
  note "updates: only those signed by the key $(printf %s "$UPDATE_PUB" | cut -c1-16) ($UPDATE_KEY)"
else
  note "updates: UNSIGNED ones are taken (no update key at $UPDATE_KEY)"
fi
zig build -Dboard=rpi5 rpi5-boot "-Dbuild-version=$(date -u +%Y.%m.%d.%H%M)-$COMMIT" "-Dbuild-stamp=$(date +%s)" ${UPDATE_PUB:+"-Dupdate-key=$UPDATE_PUB"} "$@" ||
  fail "the build failed; the card still holds its previous kernel"
[ -f zig-out/rpi5-boot/kernel8.img ] || fail "the build left no zig-out/rpi5-boot/kernel8.img"
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
  REV="$(git rev-parse --short HEAD 2>/dev/null) + uncommitted changes"
else
  REV="$(git rev-parse --short HEAD 2>/dev/null)"
fi
SIZE="$(stat -c %s zig-out/rpi5-boot/kernel8.img)"
note "kernel8.img: $SIZE bytes, from $REV"

# What goes on the card: the build's files, with the boot arguments
# naming the card's moss partition as the system's (root=<its GUID>) if
# the card has one. A card with none boots on the memory disk.
WHAT="preparing the boot files"
STAGE="$(mktemp -d)" || fail "mktemp failed"
cp zig-out/rpi5-boot/* "$STAGE/" || fail "could not stage the boot files"
MOSS_TYPE=59737b65-a8fa-4ec0-a6d9-e521d6daad3c
ROOT_ID="$(lsblk -rno PARTUUID,PARTTYPE "/dev/$DISK" | awk -v t="$MOSS_TYPE" 'tolower($2) == t { print tolower($1); exit }')"
if [ -n "$ROOT_ID" ]; then
  printf '%s root=%s\n' "$(tr -d '\n' < "$STAGE/cmdline.txt")" "$ROOT_ID" > "$STAGE/cmdline.txt.new" &&
    mv "$STAGE/cmdline.txt.new" "$STAGE/cmdline.txt" || fail "could not write cmdline.txt"
  note "the system's partition: root=$ROOT_ID"
else
  warn "this card has no moss partition; the system will run on the memory disk ($0 --format lays one out)"
fi
note "cmdline.txt: $(cat "$STAGE/cmdline.txt")"

WHAT="mounting $PART"
step "mounting $PART"
MNT="$(findmnt -no TARGET "$PART" 2>/dev/null)"
if [ -z "$MNT" ]; then
  udisksctl mount -b "$PART" >/dev/null || fail "udisksctl could not mount $PART"
  MNT="$(findmnt -no TARGET "$PART" 2>/dev/null)"
fi
[ -d "$MNT" ] || fail "$PART is not mounted"
note "at $MNT"

WHAT="copying the boot files to the card"
step "copying"
for f in "$STAGE"/*; do
  cp "$f" "$MNT/" || fail "could not copy $(basename "$f") (is the card full or write-protected?)"
  note "$(basename "$f")"
done
sync

# Read back what the card now holds, not what the page cache remembers:
# unmount, mount again, compare every file.
WHAT="verifying the copy"
step "verifying (unmount, mount again, compare)"
udisksctl unmount -b "$PART" >/dev/null || fail "could not unmount $PART to verify"
udisksctl mount -b "$PART" >/dev/null || fail "could not mount $PART again to verify"
MNT="$(findmnt -no TARGET "$PART" 2>/dev/null)"
for f in "$STAGE"/*; do
  cmp -s "$f" "$MNT/$(basename "$f")" || fail "$(basename "$f") on the card differs from the one just built"
done

WHAT="unmounting the card"
udisksctl unmount -b "$PART" >/dev/null || fail "could not unmount $PART; do not remove the card yet (run: udisksctl unmount -b $PART)"

DONE=1
printf '\n%s============================================================%s\n' "$GREEN" "$OFF"
printf '%s  CARD WRITTEN%s and verified; unmounted, safe to remove\n' "$GREEN" "$OFF"
printf '  kernel8.img  %s%s bytes%s  (%s)\n' "$GREEN" "$SIZE" "$OFF" "$REV"
printf '  the Pi'"'"'s bootloader will print: Read kernel8.img bytes %s\n' "$SIZE"
printf '%s============================================================%s\n' "$GREEN" "$OFF"
