#!/bin/sh
# Build the SD sysupgrade package (tar) from the artifacts of the last build.
#
#   ./scripts/make-sysupgrade.sh
#   LABEL=mt5700 ./scripts/make-sysupgrade.sh     # override the variant label
#   TAR=/tmp/pkg.tar ./scripts/make-sysupgrade.sh # override the output path
#
# The package is the one the SD system upgrades itself with:
#
#   sysupgrade-nradio_c2000-max/{CONTROL,kernel,root} + fwtool metadata
#
# kernel is out/sd-kernel.itb (kernel-only FIT for the kernel partition), root is
# out/rootfs.squashfs (padded to align64k(bytes_used), i.e. exactly where
# libfstools starts the f2fs overlay).  The NAND sysupgrade.itb must never be
# used: it carries the NAND device tree and writes the SPI flash layout.
#
# scripts/make-sd-image.sh calls this after packing the card image, so
# `make`/`make image` produce both artifacts.  `make sysupgrade` runs it on its
# own and only re-packs the tar.
set -eu

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC=${SRC:-}
OUT=${OUT:-$REPO_DIR/out}
BUILD_INFO=${BUILD_INFO:-$OUT/build-info.txt}

# Reuse the tree the last build recorded in build-info.txt: reused trees live
# outside build/ (SRC=/path ./scripts/build.sh --no-fetch) and only that tree
# has the host fwtool and sysupgrade-tar.sh the package is built with.
if [ -z "$SRC" ] && [ -f "$BUILD_INFO" ]; then
	SRC=$(sed -n 's/^src=//p' "$BUILD_INFO" | head -n1)
fi
[ -n "$SRC" ] || SRC=$REPO_DIR/build/immortalwrt

BOARD_DIR=nradio_c2000-max
BOARD=nradio,c2000-max
TAR_DIR=sysupgrade-nradio_c2000-max
# Must match the GPT layout in sd/pack-sd-image.py.  The kernel partition may
# have been sized dynamically when the image was packed; use the size recorded
# by the last make-sd-image.sh run so this check matches the GPT on the card.
# (The device validates against its actual kernel partition in platform.sh.)
KERNEL_PARTITION_BYTES=$(( 32 * 1024 * 1024 ))
KERNEL_PARTITION_SIZE_FILE=$OUT/kernel-partition-size
ROOTFS_SIZE=$(( 409600 * 512 ))
MIN_OVERLAY=$(( 8 * 1024 * 1024 ))

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m==>\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

pick() { # pick <env-override> <built-tool> <system-tool>
	[ -n "${1:-}" ] && { echo "$1"; return; }
	[ -x "$2" ] && { echo "$2"; return; }
	command -v "$3" 2>/dev/null || true
}

[ -d "$SRC" ] || die "no firmware build at $SRC (run scripts/build.sh first)"
[ -d "$OUT" ] || die "no output directory at $OUT"
if [ -f "$KERNEL_PARTITION_SIZE_FILE" ]; then
	KERNEL_PARTITION_BYTES=$(sed -n '1p' "$KERNEL_PARTITION_SIZE_FILE")
	case "$KERNEL_PARTITION_BYTES" in
	''|*[!0-9]*) die "bad kernel partition size in $KERNEL_PARTITION_SIZE_FILE" ;;
	esac
elif [ -f "$BUILD_INFO" ]; then
	configured=$(sed -n 's/^kernel_partition_size_spec=//p' "$BUILD_INFO" | head -n1)
	case "$configured" in
	''|32M) ;;
	*)
		die "missing $KERNEL_PARTITION_SIZE_FILE for kernel_partition_size_spec=$configured
  run 'make image' first so the actual kernel partition size is recorded"
		;;
	esac
fi
[ -f "$OUT/sd-kernel.itb" ] || die "missing $OUT/sd-kernel.itb (run 'make image' first)"
[ -f "$OUT/rootfs.squashfs" ] || die "missing $OUT/rootfs.squashfs (run 'make image' first)"
[ -f "$SRC/scripts/sysupgrade-tar.sh" ] || die "no sysupgrade-tar.sh in $SRC"

# ------------------------------------------------------------------- variant
LABEL=${LABEL:-}
if [ -f "$BUILD_INFO" ]; then
	[ -n "$LABEL" ] || LABEL=$(sed -n 's/^label=//p' "$BUILD_INFO" | head -n1)
	REV=$(sed -n 's/^ref=//p' "$BUILD_INFO" | head -n1)
else
	warn "no $BUILD_INFO; using label '${LABEL:-qmodem}'"
fi
[ -n "$LABEL" ] || LABEL=qmodem
[ -n "${REV:-}" ] || REV=$(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo unknown)
REV_SHORT=$(printf '%s' "$REV" | cut -c1-12)

IMG_NAME=${IMG_NAME:-nradio_c2000-max-SD_25.12-$LABEL.img}
TAR=${TAR:-$OUT/${IMG_NAME%.img}-sysupgrade.tar}

# ------------------------------------------------------------------------ pad
# libfstools' rootdisk takes the overlay offset from the squashfs superblock's
# bytes_used (64 KiB aligned); emmc_upgrade_tar takes it from the tar member
# length.  Pad the image to align64k(bytes_used) so both agree even when
# mksquashfs' 4 KiB padding would cross a 64 KiB boundary.
SQ="$OUT/rootfs.squashfs"
BYTES_USED=$(python3 -c \
	'import struct,sys; print(struct.unpack("<Q", open(sys.argv[1],"rb").read(48)[40:48])[0])' \
	"$SQ") || die "cannot read the squashfs superblock of $SQ"
[ "$BYTES_USED" -gt 0 ] || die "squashfs bytes_used is 0 in $SQ"
PAD=$(( (BYTES_USED + 65535) / 65536 * 65536 ))
CUR=$(stat -c %s "$SQ")
if [ "$CUR" != "$PAD" ]; then
	log "padding rootfs.squashfs $CUR -> $PAD (align64k(bytes_used=$BYTES_USED))"
	truncate -s "$PAD" "$SQ"
fi
[ $((PAD % 65536)) -eq 0 ] || die "internal error: pad $PAD is not 64 KiB aligned"
[ $((PAD + MIN_OVERLAY)) -le "$ROOTFS_SIZE" ] || \
	die "rootfs ($PAD bytes) leaves no room for the overlay in rootfs ($ROOTFS_SIZE bytes)"

# --------------------------------------------------------------------- fwtool
FWTOOL=$(pick "${FWTOOL:-}" "$SRC/staging_dir/host/bin/fwtool" fwtool)
[ -n "$FWTOOL" ] || die "host fwtool not found; run 'make firmware' once or set FWTOOL="

# ------------------------------------------------------------------------ tar
TMP="$OUT/.tmp-sysupgrade"
rm -rf "$TMP"
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT INT TERM

log "building SD sysupgrade tar"
TOPDIR="$SRC" TMPDIR="$TMP" \
	sh "$SRC/scripts/sysupgrade-tar.sh" \
		--board "$BOARD_DIR" \
		--kernel "$OUT/sd-kernel.itb" \
		--rootfs "$SQ" \
		"$TMP/package.tar" || die "sysupgrade-tar.sh failed"

# -------------------------------------------------------------------- metadata
VERSION=${VERSION:-25.12-SNAPSHOT}
META="$TMP/metadata.json"
cat > "$META" <<EOF
{"metadata_version":"1.1","compat_version":"1.0","supported_devices":["$BOARD"],"c2000_variant":"$LABEL","version":{"dist":"ImmortalWrt","version":"$VERSION","revision":"$REV_SHORT","target":"mediatek/filogic","board":"$BOARD_DIR"}}
EOF

# fwtool -I appends; -i extracts.  Never call `fwtool -i <firmware>` without a
# destination - that opens the firmware for writing and truncates it.
"$FWTOOL" -I "$META" "$TMP/package.tar" || die "fwtool could not append metadata"
"$FWTOOL" -i "$TMP/metadata.readback" "$TMP/package.tar" || \
	die "fwtool could not read the metadata back"
cmp -s "$META" "$TMP/metadata.readback" || die "metadata read-back mismatch"
tar tf "$TMP/package.tar" >/dev/null 2>&1 || die "tar is unreadable after appending metadata"

mv -f "$TMP/package.tar" "$TAR"

# ------------------------------------------------------------------- validate
# Same invariants the device enforces in platform_check_image(); catching them
# here keeps a bad package from ever reaching the card.
members=$(tar tf "$TAR" 2>/dev/null) || die "cannot list $TAR"
for member in CONTROL kernel root; do
	printf '%s\n' "$members" | grep -qx "$TAR_DIR/$member" || \
		die "missing $TAR_DIR/$member in $TAR"
done

member_size() {
	tar tvf "$TAR" 2>/dev/null | awk -v n="$TAR_DIR/$1" '$NF == n { print $3; exit }'
}
KSIZE=$(member_size kernel)
RSIZE=$(member_size root)
[ -n "$KSIZE" ] && [ -n "$RSIZE" ] || die "cannot read the member sizes of $TAR"
[ "$KSIZE" -le "$KERNEL_PARTITION_BYTES" ] || die "kernel ($KSIZE bytes) does not fit in the kernel partition ($KERNEL_PARTITION_BYTES bytes)"
[ "$RSIZE" = "$PAD" ] || die "root member is $RSIZE bytes, expected the padded $PAD"
[ "$RSIZE" -le $((ROOTFS_SIZE - MIN_OVERLAY)) ] || \
	die "rootfs ($RSIZE bytes) leaves no room for the overlay in rootfs ($ROOTFS_SIZE bytes)"

magic() {
	tar xOf "$TAR" "$TAR_DIR/$1" 2>/dev/null | dd bs=1 count=4 2>/dev/null | \
		hexdump -v -n4 -e '1/1 "%02x"'
}
[ "$(magic kernel)" = "d00dfeed" ] || die "$TAR_DIR/kernel is not a FIT image"
[ "$(magic root)" = "68737173" ] || die "$TAR_DIR/root is not a squashfs image"

# --------------------------------------------------------------------- sums
SUM_FILES=""
for f in "$IMG_NAME" sd-kernel.itb; do
	[ -f "$OUT/$f" ] && SUM_FILES="$SUM_FILES $f"
done
SUM_FILES="$SUM_FILES $(basename "$TAR")"
# shellcheck disable=SC2086
(cd "$OUT" && sha256sum $SUM_FILES > SHA256SUMS) || die "could not write $OUT/SHA256SUMS"

log "sysupgrade package: $TAR"
log "  kernel $KSIZE bytes (partition $KERNEL_PARTITION_BYTES bytes), root $RSIZE bytes (overlay at $PAD), package $(stat -c %s "$TAR") bytes"
log "  board $BOARD, variant $LABEL, revision $REV_SHORT"
log "  sha256 $(sha256sum "$TAR" | cut -d' ' -f1)"
