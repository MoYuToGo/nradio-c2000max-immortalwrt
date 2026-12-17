#!/bin/sh
# Write the most recently built SD image to a card.
#
#   sudo ./scripts/flash-sd.sh /dev/sdX
#   sudo ./scripts/flash-sd.sh /dev/sdX path/to/image.img
#
# Without an explicit image, the newest out/nradio_c2000-max-SD_25.12-*.img
# is used, so after `make MODEM_MANAGER=mt5700` you can simply run
# `make flash DEV=/dev/sdX` without naming the stack.  (Old *-bootonly.img
# files from builds before 2026-12 are still skipped.)
#
# Only ever writes to the given block device; it refuses non-removable
# devices, the device holding / or /home, and anything smaller than the image.
set -eu

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${OUT:-$REPO_DIR/out}
IMG=${2:-${IMG:-}}
DEV=${1:-}

die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ -n "$DEV" ] || die "usage: $0 /dev/sdX [image]"

# Pick the newest image unless one was given explicitly.
if [ -z "$IMG" ]; then
	# shellcheck disable=SC2086
	IMG=$(ls -1t "$OUT"/nradio_c2000-max-SD_25.12-*.img 2>/dev/null | \
		grep -v -- '-bootonly\.img$' | head -n1 || true)
	[ -n "$IMG" ] || die "no image in $OUT (build one first)"
	printf '\033[1;32m==>\033[0m newest image: %s\n' "$IMG"
fi

[ -b "$DEV" ] || die "$DEV is not a block device"
[ -f "$IMG" ] || die "image not found: $IMG"
[ "$(id -u)" = 0 ] || die "run as root (sudo)"

DEV=$(readlink -f "$DEV")
BASE=$(basename "$DEV")

# refuse the disk that carries the running system
for m in / /home /boot; do
	[ -d "$m" ] || continue
	src=$(findmnt -no SOURCE "$m" 2>/dev/null || true)
	[ -n "$src" ] || continue
	parent=$(basename "$(lsblk -no PKNAME "$src" 2>/dev/null || echo "")" 2>/dev/null || true)
	if [ "$parent" = "$BASE" ]; then
		die "$DEV holds $m - refusing to overwrite the running system"
	fi
done

[ "$(cat "/sys/block/$BASE/removable" 2>/dev/null || echo 0)" = 1 ] || \
	die "$DEV is not removable; refusing to write"

SECTORS=$(cat "/sys/block/$BASE/size")
IMG_SECTORS=$(( ($(stat -c %s "$IMG") + 511) / 512 ))
[ "$SECTORS" -ge "$IMG_SECTORS" ] || die "$DEV too small ($SECTORS < $IMG_SECTORS sectors)"

echo "target : $DEV  ($(cat "/sys/block/$BASE/device/model" 2>/dev/null || echo '?'), $((SECTORS * 512 / 1000000)) MB)"
echo "image  : $IMG ($((IMG_SECTORS * 512 / 1000000)) MB)"
printf "type YES to continue: "
read -r ans
[ "$ans" = "YES" ] || die "aborted"

dd if="$IMG" of="$DEV" bs=4M conv=fsync status=progress
sync
blockdev --flushbufs "$DEV" 2>/dev/null || true
# The image carries the 3-partition GPT; rootfs is the last partition and
# still 200 MiB.  The first boot grows it to the whole card (c2000-growfs), so
# there is nothing to fix up here.
echo "done - power off, insert the card and boot (rootfs grows to the card on first boot)"
