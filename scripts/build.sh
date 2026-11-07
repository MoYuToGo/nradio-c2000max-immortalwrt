#!/bin/sh
# Build ImmortalWrt (mediatek/filogic) for the NRadio C2000-MAX.
#
# One command builds everything: upstream clone, feeds, board patches,
# rootfs overlay, firmware image and finally the SD-card image.
#
#   ./scripts/build.sh                 # firmware + SD image
#   ./scripts/build.sh --firmware-only # stop after the sysupgrade.itb
#   ./scripts/build.sh --with-pwmfan   # enable the optional 4-pin PWM fan
#   ./scripts/build.sh --no-qmodem     # legacy 5g-up dialer instead of QModem
#   JOBS=8 ./scripts/build.sh          # limit parallelism
#   REF=<sha|branch> ./scripts/build.sh
#
set -eu

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC=${SRC:-$REPO_DIR/build/immortalwrt}
OUT=${OUT:-$REPO_DIR/out}
UPSTREAM=${UPSTREAM:-https://github.com/immortalwrt/immortalwrt.git}
# Baseline this board support was developed and tested against
# ("Merge Official Source", 2026-10-30, Linux 6.12.112).
REF=${REF:-3682a14dd5ec6382af65d7e72b5b415b5f3173a8}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 4)}
FIRMWARE_ONLY=0
NO_FETCH=0
PWM_FAN=0
QMODEM=1

usage() {
	sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
	exit 0
}

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
	case "$1" in
	--firmware-only) FIRMWARE_ONLY=1 ;;
	--with-pwmfan) PWM_FAN=1 ;;
	--no-qmodem) QMODEM=0 ;;
	--no-fetch) NO_FETCH=1 ;;
	-j) shift; JOBS=$1 ;;
	-j*) JOBS=${1#-j} ;;
	-h|--help) usage ;;
	*) die "unknown option: $1 (try --help)" ;;
	esac
	shift
done

# ---------------------------------------------------------------- dependencies
missing=""
for c in git make gcc g++ python3 rsync unzip gawk wget tar; do
	command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done
[ -n "$missing" ] && die "missing host tools:$missing
  Debian/Ubuntu: sudo apt install build-essential git python3 rsync unzip gawk wget \
      libncurses-dev libssl-dev zlib1g-dev file
  Arch:          sudo pacman -S base-devel git python rsync unzip gawk wget ncurses openssl zlib file"

# mkfs.f2fs is needed by the SD image step only
if [ "$FIRMWARE_ONLY" = 0 ]; then
	command -v mkfs.f2fs >/dev/null 2>&1 || \
		die "mkfs.f2fs not found (install f2fs-tools)"
fi

mkdir -p "$OUT"

# ------------------------------------------------------------------ source tree
tarball_fallback() {
	log "git fetch failed, falling back to source tarball"
	url="https://codeload.github.com/immortalwrt/immortalwrt/tar.gz/$REF"
	tmp="$OUT/.src.tar.gz"
	rm -rf "$SRC"
	mkdir -p "$SRC"
	if command -v wget >/dev/null 2>&1; then
		wget -q -O "$tmp" "$url" || return 1
	elif command -v curl >/dev/null 2>&1; then
		curl -fsSL -o "$tmp" "$url" || return 1
	else
		return 1
	fi
	tar -xzf "$tmp" -C "$SRC" --strip-components=1 || return 1
	rm -f "$tmp"
	log "source tree extracted from tarball (no .git, patches still apply)"
}

fetch_source() {
	if [ -d "$SRC/.git" ]; then
		cur=$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)
		[ "$cur" = "$REF" ] && { log "source tree already at $REF"; return 0; }
		log "fetching $REF into existing tree"
		if git -C "$SRC" fetch --depth 1 origin "$REF"; then
			git -C "$SRC" checkout -q FETCH_HEAD
			return 0
		fi
		tarball_fallback
		return
	fi
	log "cloning $UPSTREAM @ $REF"
	mkdir -p "$(dirname "$SRC")"
	git init -q "$SRC"
	git -C "$SRC" remote add origin "$UPSTREAM"
	if git -C "$SRC" fetch --depth 1 origin "$REF"; then
		git -C "$SRC" checkout -q FETCH_HEAD
		return 0
	fi
	tarball_fallback
}

[ -d "$SRC" ] || NO_FETCH=0
if [ "$NO_FETCH" = 0 ]; then
	fetch_source || die "could not obtain source tree; pre-seed $SRC and rerun with --no-fetch"
elif [ ! -d "$SRC" ]; then
	die "--no-fetch given but $SRC does not exist"
fi

cd "$SRC"

# ------------------------------------------------------------------------ feeds
cp "$REPO_DIR/configs/feeds.conf" feeds.conf
if [ "$QMODEM" = 1 ]; then
	if [ -n "${QMODEM_FEED:-}" ]; then
		echo "$QMODEM_FEED" >> feeds.conf
	else
		cat "$REPO_DIR/configs/qmodem.feed" >> feeds.conf
	fi
fi

if [ ! -d feeds/packages ] || [ ! -d feeds/luci ]; then
	log "updating feeds"
	./scripts/feeds update -a
	log "installing feeds"
	./scripts/feeds install -a
fi

if [ "$QMODEM" = 1 ] && [ ! -d feeds/qmodem ]; then
	log "updating qmodem feed"
	./scripts/feeds update qmodem
	log "installing qmodem packages"
	./scripts/feeds install -a -p qmodem
fi

# ---------------------------------------------------------------------- patches
log "applying board patches"
for p in "$REPO_DIR"/patches/*.patch; do
	if git apply --check "$p" 2>/dev/null; then
		git apply "$p"
		log "  $(basename "$p")"
	elif git apply --reverse --check "$p" 2>/dev/null; then
		log "  $(basename "$p") (already applied)"
	else
		die "patch does not apply: $p"
	fi
done

if [ "$PWM_FAN" = 1 ]; then
	log "enabling optional PWM fan support"
	for p in "$REPO_DIR"/patches/optional/*.patch; do
		[ -f "$p" ] || continue
		if git apply --check "$p" 2>/dev/null; then
			git apply "$p"
			log "  $(basename "$p")"
		elif git apply --reverse --check "$p" 2>/dev/null; then
			log "  $(basename "$p") (already applied)"
		else
			die "patch does not apply: $p"
		fi
	done
fi

# ---------------------------------------------------------------- rootfs overlay
log "installing rootfs overlay"
mkdir -p files
cp -a "$REPO_DIR/files/." files/
if [ "$QMODEM" = 0 ]; then
	log "installing legacy 5g-up overlay"
	cp -a "$REPO_DIR/extras/5g-up/." files/
fi

# ----------------------------------------------------------------------- config
log "writing .config"
cp "$REPO_DIR/configs/config" .config
if [ "$QMODEM" = 1 ]; then
	# QModem stack on top of the base config
	cat "$REPO_DIR/configs/qmodem.config" >> .config
	log "  QModem symbols merged into .config"
fi
if [ "$PWM_FAN" = 1 ]; then
	# extra kernel symbols on top of the default .config
	cat "$REPO_DIR/configs/pwmfan.config" >> .config
	log "  PWM fan symbols merged into .config"
fi
make -s defconfig >/dev/null

# ------------------------------------------------------------------------ build
log "downloading sources"
make -j"$JOBS" download >/dev/null 2>&1 || log "  (download had errors, build may retry)"

log "building firmware with -j$JOBS (this takes a while)"
make -j"$JOBS" || die "build failed"

FW=bin/targets/mediatek/filogic
[ -f "$FW/immortalwrt-mediatek-filogic-nradio_c2000-max-squashfs-sysupgrade.itb" ] || \
	die "expected firmware image not found in $FW"

ls -l "$FW"/*nradio_c2000-max*

if [ "$FIRMWARE_ONLY" = 1 ]; then
	log "firmware build done: $SRC/$FW"
	exit 0
fi

# --------------------------------------------------------------------- SD image
SRC="$SRC" OUT="$OUT" "$REPO_DIR/scripts/make-sd-image.sh"
