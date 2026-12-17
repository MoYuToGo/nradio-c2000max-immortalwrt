#!/bin/sh
# Assemble the bootable SD-card image from a finished firmware build.
#
# Runs automatically at the end of scripts/build.sh, but can also be called on
# its own (e.g. after tweaking overlay/ or the board device tree):
#
#   ./scripts/make-sd-image.sh
#   MODEM_MANAGER=mt5700 ./scripts/make-sd-image.sh  # must match the last build
#   KERNEL_PARTITION_SIZE=dynamic ./scripts/make-sd-image.sh  # minimal kernel partition
#
# The image label and the default kernel partition size come from
# out/build-info.txt, which scripts/build.sh writes.  KERNEL_PARTITION_SIZE
# overrides the size for this packing only: <size>, dynamic, or dynamic+<size>.
# This script only re-packs the rootfs of the *last* build, so asking for a
# different variant is an error (override with FORCE=1).
set -eu

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC=${SRC:-}
OUT=${OUT:-$REPO_DIR/out}
FORCE=${FORCE:-0}
SYSUPGRADE=${SYSUPGRADE:-1}
BUILD_INFO=${BUILD_INFO:-$OUT/build-info.txt}
KERNEL_PARTITION_SIZE=${KERNEL_PARTITION_SIZE:-}

# Reuse the tree the last build recorded in build-info.txt: reused trees live
# outside build/ (SRC=/path ./scripts/build.sh --no-fetch).
if [ -z "$SRC" ] && [ -f "$BUILD_INFO" ]; then
	SRC=$(sed -n 's/^src=//p' "$BUILD_INFO" | head -n1)
fi
[ -n "$SRC" ] || SRC=$REPO_DIR/build/immortalwrt

# MODEM_MANAGER is the pre-axis name.
MODEM=${MODEM:-${MODEM_MANAGER:-}}
WIFI=${WIFI:-}

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------- variant
# The last build recorded its variant; never label an image with another one.
LABEL=""
if [ -f "$BUILD_INFO" ]; then
	LABEL=$(sed -n 's/^label=//p' "$BUILD_INFO" | head -n1)
	[ -n "$KERNEL_PARTITION_SIZE" ] || KERNEL_PARTITION_SIZE=$(sed -n 's/^kernel_partition_size_spec=//p' "$BUILD_INFO" | head -n1)
	bi_modem=$(sed -n 's/^modem=//p' "$BUILD_INFO" | head -n1)
	bi_wifi=$(sed -n 's/^wifi=//p' "$BUILD_INFO" | head -n1)
	for pair in "modem:$MODEM:$bi_modem" "wifi:$WIFI:$bi_wifi"; do
		axis=${pair%%:*}
		rest=${pair#*:}
		want=${rest%%:*}
		have=${rest#*:}
		[ -n "$want" ] && [ -n "$have" ] || continue
		[ "$want" = "$have" ] && continue
		[ "$FORCE" = 1 ] && continue
		case "$axis" in
		modem) var=MODEM_MANAGER ;;
		*) var=$(printf '%s' "$axis" | tr 'a-z' 'A-Z') ;;
		esac
		die "the last build was $axis=$have, not $axis=$want
  'make image' only re-packs the rootfs of the last build. Rebuild with
  'make $var=$want', or pass FORCE=1 to label it $want anyway."
	done
	log "last build: $LABEL ($BUILD_INFO)"
	# The rootfs in build_dir/ belongs to the last *compiled* configuration.
	stage=$(sed -n 's/^stage=//p' "$BUILD_INFO" | head -n1)
	bi_cfg=$(sed -n 's/^config_sha256=//p' "$BUILD_INFO" | head -n1)
	if [ -n "$stage" ] && [ "$stage" != build ] && [ "$FORCE" != 1 ]; then
		die "the last build stopped after variant preparation (stage=$stage)
  build_dir/ still holds the rootfs of an older variant. Run 'make' first,
  or pass FORCE=1 if you really know the tree matches."
	fi
	if [ -n "$bi_cfg" ] && [ -f "$SRC/.config" ] && [ "$FORCE" != 1 ]; then
		cur=$(sha256sum "$SRC/.config" | cut -d' ' -f1)
		if [ "$cur" != "$bi_cfg" ]; then
			die "the source tree's .config changed since the last build
  (variant switch or menuconfig). Rebuild with 'make', or pass FORCE=1."
		fi
	fi
else
	if [ -n "$MODEM" ] || [ -n "$WIFI" ]; then
		LABEL=$MODEM
		[ -z "$WIFI" ] || [ "$WIFI" = mt76 ] || LABEL=${LABEL:-qmodem}-$WIFI
	fi
	[ -n "$LABEL" ] || LABEL=qmodem
	log "no build-info.txt; labelling the image '$LABEL' from the command line"
fi

[ -n "$KERNEL_PARTITION_SIZE" ] || KERNEL_PARTITION_SIZE=32M
log "kernel partition: $KERNEL_PARTITION_SIZE"

IMG_NAME=${IMG_NAME:-nradio_c2000-max-SD_25.12-$LABEL.img}

[ -d "$SRC" ] || die "no firmware build at $SRC (run scripts/build.sh first)"
mkdir -p "$OUT"

# ------------------------------------------------------------------- locations
LINUX_DIR=$(ls -d "$SRC"/build_dir/target-*/linux-mediatek_filogic/linux-* 2>/dev/null | head -1)
KERNEL_IMAGE=$(ls "$SRC"/build_dir/target-*/linux-mediatek_filogic/Image 2>/dev/null | head -1)
TARGET_ROOT=$(ls -d "$SRC"/build_dir/target-*/root-mediatek 2>/dev/null | head -1)
DTS="$SRC/target/linux/mediatek/dts/mt7987a-nradio-c2000-max-sd.dts"

[ -n "$LINUX_DIR" ] || die "kernel build directory missing under $SRC/build_dir"
[ -n "$KERNEL_IMAGE" ] && [ -f "$KERNEL_IMAGE" ] || die "kernel Image missing"
[ -n "$TARGET_ROOT" ] && [ -d "$TARGET_ROOT" ] || die "root-mediatek missing"
[ -f "$DTS" ] || die "board device tree missing: $DTS
  run scripts/build.sh once (it copies dts/ into the tree), or scripts/reset-src.sh"

# ----------------------------------------------------------------------- tools
pick() { # pick <env-override> <built-tool> <system-tool>
	[ -n "${1:-}" ] && { echo "$1"; return; }
	[ -x "$2" ] && { echo "$2"; return; }
	command -v "$3" 2>/dev/null || true
}

MKIMAGE=$(pick "${MKIMAGE:-}" "$SRC/staging_dir/host/bin/mkimage" mkimage)
MKSQUASHFS=$(pick "${MKSQUASHFS:-}" "$SRC/staging_dir/host/bin/mksquashfs4" mksquashfs)
DTC=$(pick "${DTC:-}" "$LINUX_DIR/scripts/dtc/dtc" dtc)
CPP=${CPP:-$(command -v cpp || true)}
# Cross compiler for the board helper that grows rootfs on first boot (see src/).
CROSS_CC=$(ls "$SRC"/staging_dir/toolchain-*/bin/*-openwrt-linux-musl-gcc 2>/dev/null | head -1)

[ -n "$MKIMAGE" ] || die "mkimage not found (built by the firmware build, or install u-boot-tools)"
[ -n "$MKSQUASHFS" ] || die "mksquashfs not found (install squashfs-tools)"
[ -n "$DTC" ] || die "dtc not found (install device-tree-compiler)"
[ -n "$CPP" ] || die "cpp not found (install a C preprocessor)"

# ------------------------------------------------------- 1. SD device tree (DTB)
log "compiling SD device tree"
$CPP -nostdinc \
	-I"$LINUX_DIR/scripts/dtc/include-prefixes" \
	-I"$LINUX_DIR/arch/arm64/boot/dts" \
	-I"$SRC/target/linux/mediatek/dts" \
	-undef -D__DTS__ -x assembler-with-cpp \
	"$DTS" -o "$OUT/sd.dts" 2>"$OUT/sd-dtc.log" || {
		cat "$OUT/sd-dtc.log" >&2
		die "cpp failed on $DTS"
	}
$DTC -I dts -O dtb -o "$OUT/sd.dtb" "$OUT/sd.dts" 2>>"$OUT/sd-dtc.log" || {
	cat "$OUT/sd-dtc.log" >&2
	die "dtc failed (warnings are normal, errors are not)"
	}
log "  $OUT/sd.dtb ($(stat -c %s "$OUT/sd.dtb") bytes)"

# ----------------------------------------------- 2. kernel FIT (kernel partition)
log "building kernel FIT"
sed -e "s|@KERNEL@|$KERNEL_IMAGE|g" -e "s|@DTB@|$OUT/sd.dtb|g" \
	"$REPO_DIR/sd/sd-kernel.its.in" > "$OUT/sd-kernel.its"
$MKIMAGE -f "$OUT/sd-kernel.its" "$OUT/sd-kernel.itb" >/dev/null
log "  $OUT/sd-kernel.itb ($(stat -c %s "$OUT/sd-kernel.itb") bytes)"

# ------------------------------------------- 3. board helper (first-boot grow)
# c2000-growfs rewrites the GPT so rootfs fills the card and tells the running
# kernel about it before libfstools formats the overlay (lib/preinit/79-...).
# It is compiled here so it is part of the squashfs (and therefore of the
# sysupgrade tar as well).
[ -n "$CROSS_CC" ] && [ -x "$CROSS_CC" ] || die "cross compiler not found under $SRC/staging_dir
  run 'make' once (or scripts/build.sh) so the OpenWrt toolchain exists"
log "building c2000-growfs"
STAGING_DIR="$SRC/staging_dir" \
	$CROSS_CC -Os -s -static -o "$OUT/c2000-growfs" "$REPO_DIR/src/c2000-growfs.c" || \
	die "failed to compile src/c2000-growfs.c"
mkdir -p "$TARGET_ROOT/usr/sbin"
install -m 0755 "$OUT/c2000-growfs" "$TARGET_ROOT/usr/sbin/c2000-growfs"
log "  $OUT/c2000-growfs ($(stat -c %s "$OUT/c2000-growfs") bytes, static)"

# --------------------------------------------------------------- 4. rootfs
log "building squashfs"
rm -f "$OUT/rootfs.squashfs"
$MKSQUASHFS "$TARGET_ROOT" "$OUT/rootfs.squashfs" \
	-comp xz -b 262144 -no-xattrs -all-root -noappend -no-progress >/dev/null
log "  $OUT/rootfs.squashfs ($(stat -c %s "$OUT/rootfs.squashfs") bytes)"

# Pad the squashfs to align64k(bytes_used).  libfstools' rootdisk starts the
# overlay there, while emmc_upgrade_tar starts it at the tar member length;
# mksquashfs' 4 KiB padding can cross a 64 KiB boundary and make the two
# disagree (upgrade succeeds but the config disappears).  Keeping the file at
# align64k(bytes_used) makes the card image, the sysupgrade tar and rootdisk
# all use the same offset.  The extra bytes are zero and ignored when mounting.
BYTES_USED=$(python3 -c \
	'import struct,sys; print(struct.unpack("<Q", open(sys.argv[1],"rb").read(48)[40:48])[0])' \
	"$OUT/rootfs.squashfs") || die "cannot read the squashfs superblock"
[ "$BYTES_USED" -gt 0 ] || die "squashfs bytes_used is 0"
PAD=$(( (BYTES_USED + 65535) / 65536 * 65536 ))
truncate -s "$PAD" "$OUT/rootfs.squashfs"
log "  padded to $PAD bytes (align64k of bytes_used=$BYTES_USED)"

# --------------------------------------------------- 5. fit check for rootfs
# rootfs is 200 MiB in the image and grows to the whole card on first boot.  The
# overlay is *not* pre-formatted any more: libfstools creates it on the first
# boot, at the size the kernel sees then (i.e. the grown partition), which is
# how the overlay ends up filling the card.  Only the squashfs must fit.
SQ=$PAD
# Must match ROOTFS_SIZE in sd/pack-sd-image.py.
ROOTFS_SIZE=$(( 409600 * 512 ))
OFF=$(( (SQ + 65535) / 65536 * 65536 ))
[ "$SQ" -le $(( ROOTFS_SIZE - 8 * 1024 * 1024 )) ] || die "squashfs too large for rootfs"
log "rootfs: squashfs ${SQ} bytes, overlay from +${OFF} created on first boot"

# ------------------------------------------------------------- 6. pack the card
log "packing SD image"
python3 "$REPO_DIR/sd/pack-sd-image.py" \
	--gpt-source "$REPO_DIR/sd/gpt-prefix.bin" \
	--kernel "$OUT/sd-kernel.itb" \
	--squashfs "$OUT/rootfs.squashfs" \
	--kernel-partition-size "$KERNEL_PARTITION_SIZE" \
	--kernel-partition-size-file "$OUT/kernel-partition-size" \
	--out "$OUT/$IMG_NAME"

# ------------------------------------------------------- 7. sysupgrade tar
# The SD system upgrades itself with a tar (emmc_upgrade_tar); the NAND
# sysupgrade.itb must never be used on the card.  SYSUPGRADE=0 skips it and
# `make sysupgrade` can build it later from the same artifacts.
if [ "$SYSUPGRADE" != 0 ]; then
	SRC="$SRC" OUT="$OUT" LABEL="$LABEL" IMG_NAME="$IMG_NAME" \
		"$REPO_DIR/scripts/make-sysupgrade.sh"
else
	(cd "$OUT" && sha256sum "$IMG_NAME" sd-kernel.itb > SHA256SUMS)
	log "SYSUPGRADE=0: skipped the sysupgrade package"
fi

log "done: $OUT/$IMG_NAME"
