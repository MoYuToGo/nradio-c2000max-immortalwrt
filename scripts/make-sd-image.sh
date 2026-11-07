#!/bin/sh
# Assemble the bootable SD-card image from a finished firmware build.
#
# Runs automatically at the end of scripts/build.sh, but can also be called
# on its own (e.g. after tweaking files/ or the SD device tree):
#
#   ./scripts/make-sd-image.sh
#   FACTORY=/path/to/factory.bin ./scripts/make-sd-image.sh   # include p3
#
set -eu

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC=${SRC:-$REPO_DIR/build/immortalwrt}
OUT=${OUT:-$REPO_DIR/out}
FACTORY=${FACTORY:-}

IMG_NAME=${IMG_NAME:-nradio_c2000-max-SD_25.12-wifi.img}

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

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
[ -f "$DTS" ] || die "SD device tree missing: $DTS (did the patches apply?)"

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
MKFS_F2FS=${MKFS_F2FS:-$(command -v mkfs.f2fs || true)}

[ -n "$MKIMAGE" ] || die "mkimage not found (built by the firmware build, or install u-boot-tools)"
[ -n "$MKSQUASHFS" ] || die "mksquashfs not found (install squashfs-tools)"
[ -n "$DTC" ] || die "dtc not found (install device-tree-compiler)"
[ -n "$CPP" ] || die "cpp not found (install a C preprocessor)"
[ -n "$MKFS_F2FS" ] || die "mkfs.f2fs not found (install f2fs-tools)"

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

# ------------------------------------------------- 2. kernel-only FIT for p5
log "building kernel FIT"
sed -e "s|@KERNEL@|$KERNEL_IMAGE|g" -e "s|@DTB@|$OUT/sd.dtb|g" \
	"$REPO_DIR/sd/sd-kernel.its.in" > "$OUT/sd-kernel.its"
$MKIMAGE -f "$OUT/sd-kernel.its" "$OUT/sd-kernel.itb" >/dev/null
log "  $OUT/sd-kernel.itb ($(stat -c %s "$OUT/sd-kernel.itb") bytes)"

# --------------------------------------------------------------- 3. rootfs
log "building squashfs"
rm -f "$OUT/rootfs.squashfs"
$MKSQUASHFS "$TARGET_ROOT" "$OUT/rootfs.squashfs" \
	-comp xz -b 262144 -no-xattrs -all-root -noappend -no-progress >/dev/null
log "  $OUT/rootfs.squashfs ($(stat -c %s "$OUT/rootfs.squashfs") bytes)"

# ------------------------------------------------------- 4. f2fs overlay in p6
SQ=$(stat -c %s "$OUT/rootfs.squashfs")
OFF=$(( (SQ + 65535) / 65536 * 65536 ))
P6_SIZE=$(( 409600 * 512 ))
OVL_SIZE=$(( P6_SIZE - OFF ))
[ "$OVL_SIZE" -gt $(( 8 * 1024 * 1024 )) ] || die "squashfs too large for p6"

log "creating f2fs overlay (offset $OFF, $(($OVL_SIZE / 1048576)) MiB)"
rm -f "$OUT/overlay.img"
truncate -s "$OVL_SIZE" "$OUT/overlay.img"
$MKFS_F2FS -f -l rootfs_data "$OUT/overlay.img" >/dev/null 2>&1 || \
	die "mkfs.f2fs failed"

# ------------------------------------------------------------- 5. pack the card
log "packing SD image"
FACTORY_ARG=""
if [ -n "$FACTORY" ]; then
	[ -f "$FACTORY" ] || die "FACTORY file not found: $FACTORY"
	FACTORY_ARG="--factory $FACTORY"
fi

# shellcheck disable=SC2086
python3 "$REPO_DIR/sd/pack-sd-image.py" \
	--gpt-source "$REPO_DIR/sd/gpt-prefix.bin" \
	--kernel "$OUT/sd-kernel.itb" \
	--squashfs "$OUT/rootfs.squashfs" \
	--overlay "$OUT/overlay.img" \
	--out "$OUT/$IMG_NAME" \
	--bootonly "$OUT/$(basename "$IMG_NAME" .img)-bootonly.img" \
	$FACTORY_ARG

(cd "$OUT" && sha256sum "$IMG_NAME" "$(basename "$IMG_NAME" .img)-bootonly.img" sd-kernel.itb > SHA256SUMS)
log "done: $OUT/$IMG_NAME"
