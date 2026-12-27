#!/bin/sh
# Build ImmortalWrt (mediatek/filogic) for the NRadio C2000-MAX.
#
# A build is described by independent "axes". Each axis has named variants,
# and the selection is composed instead of enumerated:
#
#   --modem=<id>    cellular management stack   (default: qmodem)
#   --wifi=<id>     Wi-Fi driver stack          (default: mt76)
#   --with-pwmfan   optional 4-pin PWM fan      (off by default)
#
# A variant may contribute any of the following; all are optional:
#
#   configs/variants/<axis>/<id>.config   .config fragment; its presence defines the id
#   configs/variants/<axis>/<id>.feed     src-git / src-link / src-pkg / install / toolchain
#   overlay/<axis>/<id>/                  rootfs overlay, layered over overlay/base/
#   patches/<axis>/<id>/*.patch           applied after the board patches
#   kconf/<axis>/<id>.config              target kernel config fragment
#   srcoverlay/<axis>/<id>/               new files copied verbatim into $SRC
#   dts/wifi-<id>.dtsi                    wifi axis only: child node under pcie@0,0
#
# Variants on the same axis are mutually exclusive: every package declared by a
# non-selected sibling is forced off before `make defconfig` and verified
# afterwards, together with every package the selected variants require. That
# is what makes switching stacks in a reused source tree safe.
#
# Examples
#   ./scripts/build.sh                          # qmodem + mt76, firmware + SD image + tar
#   ./scripts/build.sh --modem=mt5700           # luci-app-mt5700 stack
#   ./scripts/build.sh --wifi=mtk               # (once a vendor variant exists)
#   ./scripts/build.sh --prepare-only           # stop after variant verification
#   ./scripts/build.sh --firmware-only          # stop after kernel/rootfs build
#   SYSUPGRADE=0 ./scripts/build.sh             # skip the SD sysupgrade tar
#   ./scripts/build.sh --with-pwmfan            # enable the optional fan
#   ALL_KMODS=1 ./scripts/build.sh              # build every kernel module package
#   SIGN_KEY=key.pem ./scripts/build.sh         # sign APK indexes with this key
#   ALL_KMODS=1 SIGN_KEY=key.pem ./scripts/build.sh
#   ./scripts/build.sh --kernel-partition-size=dynamic      # minimal kernel partition
#   ./scripts/build.sh --kernel-partition-size=dynamic+8M   # minimal + 8 MiB headroom
#   ./scripts/build.sh --list-variants
#   JOBS=8 ./scripts/build.sh
#   REF=<sha|branch> ./scripts/build.sh
set -eu

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC=${SRC:-$REPO_DIR/build/immortalwrt}
OUT=${OUT:-$REPO_DIR/out}
UPSTREAM=${UPSTREAM:-https://github.com/immortalwrt/immortalwrt.git}
# Baseline this board support was developed and tested against
# (openwrt-25.12 at 2026-12-23, Linux 6.12.122).
REF=${REF:-8ad73ba681cad9344e94cd4ca2093d681fe28471}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 4)}

FIRMWARE_ONLY=0
PREPARE_ONLY=0
NO_FETCH=0
PWM_FAN=${PWM_FAN:-0}
ALL_KMODS=${ALL_KMODS:-0}
SIGN_KEY=${SIGN_KEY:-}
KERNEL_PARTITION_SIZE=${KERNEL_PARTITION_SIZE:-32M}
VERSION=${VERSION:-25.12}

# MODEM_MANAGER is the pre-axis name of MODEM; keep it working.
MODEM=${MODEM:-}
if [ -z "$MODEM" ] && [ -n "${MODEM_MANAGER:-}" ]; then
	MODEM=$MODEM_MANAGER
fi
[ -n "$MODEM" ] || MODEM=qmodem
WIFI=${WIFI:-mt76}

VROOT=$REPO_DIR/configs/variants
AXES="modem wifi hw"

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m==>\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
	cat <<'EOF'
Usage: scripts/build.sh [options]

  --modem=<id>        cellular stack (default: qmodem)
  --modem-manager=<id>   alias for --modem
  --wifi=<id>         Wi-Fi driver stack (default: mt76)
  --with-pwmfan       enable the optional 4-pin PWM fan
  --all-kmods         build every kernel module package (default: off)
  --sign-key=<path>   APK signing key (EC PEM private key); the public half is
                      derived and installed into the source tree
  --kernel-partition-size=<spec>
                      kernel partition size: a fixed size such as 32M (the
                      default), dynamic (exactly the built kernel FIT), or
                      dynamic+<size> (FIT plus a margin, e.g. dynamic+8M).
                      Dynamic sizes minimize the SD image, but leave little or
                      no room for a later, larger kernel; the image's kernel
                      partition is fixed once written, so sysupgrade can fail
                      to fit a future kernel in such a card.
  --no-qmodem         deprecated alias for --modem=simple
  --prepare-only      resolve/verify variants and stop before compiling
  --firmware-only     stop after building kernel and rootfs (no SD image)
  --no-fetch          use the existing source tree at $SRC
  --list-variants     list the available variants and exit
  -j<N>               parallel build jobs (default: nproc)
  -h, --help          show this help

Environment:
  SRC=/path/to/immortalwrt   pre-seeded source tree
  OUT=/path/to/out           output directory
  MODEM / WIFI               same as --modem / --wifi
  ALL_KMODS=0|1              same as --all-kmods
  SIGN_KEY=/path/key.pem     same as --sign-key
  KERNEL_PARTITION_SIZE=<spec>
                             same as --kernel-partition-size
  REF=<sha|branch>           upstream revision (default: pinned 6.12 baseline)
  MODEM_FEED / WIFI_FEED     override a feed file, e.g. "src-link modem /path/repo"
  QMODEM_FEED / FIVEGMODEM_FEED
                             legacy names for MODEM_FEED (matched by --modem)
  MT5700_SRC=/path           use a local luci-app-mt5700 checkout (offline)
  MT5700_TC=/path            toolchain dir for the mt5700 Rust backend

Variant files (see configs/variants/*/*.config):
  <id>.config  .config fragment          <id>.feed  feed / package / toolchain rules
EOF
	exit 0
}

valid_size_spec() {
	case "$1" in
	''|*[!0-9KkMmGg]*) return 1 ;;
	*[KkMmGg])
		number=${1%?}
		[ -n "$number" ] || return 1
		case "$number" in *[!0-9]*) return 1 ;; esac
		;;
	*)
		case "$1" in *[!0-9]*) return 1 ;; esac
		;;
	esac
	return 0
}

validate_kernel_partition_size() {
	case "$1" in
	dynamic) return 0 ;;
	dynamic+*)
		valid_size_spec "${1#dynamic+}" || return 1
		;;
	*)
		valid_size_spec "$1" || return 1
		case "$1" in *[1-9]*) ;; *) return 1 ;; esac
		;;
	esac
	return 0
}

while [ $# -gt 0 ]; do
	case "$1" in
	--modem=*) MODEM=${1#*=} ;;
	--modem) shift; [ $# -gt 0 ] || die "--modem needs a value"; MODEM=$1 ;;
	--modem-manager=*) MODEM=${1#*=} ;;
	--modem-manager)
		shift; [ $# -gt 0 ] || die "--modem-manager needs a value"; MODEM=$1 ;;
	--wifi=*) WIFI=${1#*=} ;;
	--wifi) shift; [ $# -gt 0 ] || die "--wifi needs a value"; WIFI=$1 ;;
	--no-qmodem)
		[ "$MODEM" = qmodem ] || die "--no-qmodem conflicts with --modem=$MODEM"
		MODEM=simple
		;;
	--with-pwmfan|--pwmfan) PWM_FAN=1 ;;
	--all-kmods|--with-all-kmods) ALL_KMODS=1 ;;
	--sign-key=*) SIGN_KEY=${1#*=} ;;
	--sign-key)
		shift; [ $# -gt 0 ] || die "--sign-key needs a value"; SIGN_KEY=$1 ;;
	--kernel-partition-size=*) KERNEL_PARTITION_SIZE=${1#*=} ;;
	--kernel-partition-size)
		shift; [ $# -gt 0 ] || die "--kernel-partition-size needs a value"; KERNEL_PARTITION_SIZE=$1 ;;
	--prepare-only) PREPARE_ONLY=1 ;;
	--firmware-only) FIRMWARE_ONLY=1 ;;
	--no-fetch) NO_FETCH=1 ;;
	--list-variants) LIST_VARIANTS=1 ;;
	-j) shift; [ $# -gt 0 ] || die "-j needs a value"; JOBS=$1 ;;
	-j*) JOBS=${1#-j} ;;
	-h|--help) usage ;;
	*) die "unknown option: $1 (try --help)" ;;
	esac
	shift
done

validate_kernel_partition_size "$KERNEL_PARTITION_SIZE" || die "invalid --kernel-partition-size '$KERNEL_PARTITION_SIZE'
  use a size such as 32M, dynamic, or dynamic+8M (K/M/G suffixes are 1024-based)"

# --------------------------------------------------------------- variant model
axis_ids() { # axis -> ids (one per line)
	for f in "$VROOT/$1"/*.config; do
		[ -f "$f" ] || continue
		b=${f##*/}
		printf '%s\n' "${b%.config}"
	done
}

variant_config() { printf '%s/%s/%s.config' "$VROOT" "$1" "$2"; }
variant_feed() { printf '%s/%s/%s.feed' "$VROOT" "$1" "$2"; }
variant_overlay() { printf '%s/overlay/%s/%s' "$REPO_DIR" "$1" "$2"; }
variant_patches() { printf '%s/patches/%s/%s' "$REPO_DIR" "$1" "$2"; }
variant_kconf() { printf '%s/kconf/%s/%s.config' "$REPO_DIR" "$1" "$2"; }
variant_srcoverlay() { printf '%s/srcoverlay/%s/%s' "$REPO_DIR" "$1" "$2"; }

list_variants() {
	for axis in $AXES; do
		printf '%-6s %s\n' "$axis" "$(axis_ids "$axis" | tr '\n' ' ')"
	done
	printf '\nselected: modem=%s wifi=%s hw=%s\n' "$MODEM" "$WIFI" "${HW:-none}"
}

# HW is the third axis; it has a single boolean-ish variant today.
if [ "$PWM_FAN" = 1 ]; then HW=pwmfan; else HW=; fi

if [ "${LIST_VARIANTS:-0}" = 1 ]; then
	list_variants
	exit 0
fi

validate_variant() {
	[ -f "$(variant_config "$1" "$2")" ] || \
		die "unknown $1 variant '$2' (available: $(axis_ids "$1" | tr '\n' ' '))"
}
validate_variant modem "$MODEM"
validate_variant wifi "$WIFI"
[ -z "$HW" ] || validate_variant hw "$HW"

SELECTED="modem:$MODEM wifi:$WIFI"
if [ -n "$HW" ]; then
	SELECTED="$SELECTED hw:$HW"
fi

# Only the default value of each axis is omitted from the image name, so
# existing names ("...-qmodem.img") do not change.
LABEL=$MODEM
[ "$WIFI" = mt76 ] || LABEL=$LABEL-$WIFI
if [ -n "$HW" ]; then LABEL=$LABEL-$HW; fi

export MODEM WIFI LABEL
log "variant: modem=$MODEM wifi=$WIFI hw=${HW:-none} (label: $LABEL)"

# ---------------------------------------------------------------- dependencies
missing=""
for c in git make gcc g++ python3 rsync unzip gawk wget tar perl openssl; do
	command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done
[ -n "$missing" ] && die "missing host tools:$missing
  Debian/Ubuntu: sudo apt install build-essential git python3 rsync unzip gawk wget \
      libncurses-dev libssl-dev zlib1g-dev file
  Arch:          sudo pacman -S base-devel git python rsync unzip gawk wget ncurses openssl zlib file"

# mkfs.f2fs is needed by the SD image step only
if [ "$FIRMWARE_ONLY" = 0 ] && [ "$PREPARE_ONLY" = 0 ]; then
	command -v mkfs.f2fs >/dev/null 2>&1 || \
		die "mkfs.f2fs not found (install f2fs-tools)"
fi

mkdir -p "$OUT"

# A relative SIGN_KEY is relative to the repository root; the build cd's into
# $SRC below, so resolve it while the caller's intent is still unambiguous.
case "$SIGN_KEY" in
''|/*) ;;
*) SIGN_KEY=$REPO_DIR/$SIGN_KEY ;;
esac
if [ -n "$SIGN_KEY" ] && [ ! -f "$SIGN_KEY" ]; then
	die "signing key not found: $SIGN_KEY"
fi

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

# ---------------------------------------------------------------- APK signing
# OpenWrt signs the APK package indexes with $TOPDIR/private-key.pem and embeds
# $TOPDIR/public-key.pem into the image (package/base-files).  Installing a key
# here therefore does two things at once: the kmods feed is signed with it, and
# every image built from this tree trusts it.
key_fingerprint() {
	[ -s "$SRC/public-key.pem" ] || return 0
	openssl pkey -pubin -in "$SRC/public-key.pem" -outform DER 2>/dev/null | \
		sha256sum | cut -d' ' -f1
}

if [ -n "$SIGN_KEY" ]; then
	log "installing APK signing key: $SIGN_KEY"
	tmp_pub="$OUT/.signing-public.pem"
	openssl pkey -in "$SIGN_KEY" -pubout -out "$tmp_pub" 2>/dev/null || \
		die "not a usable EC/APK signing key: $SIGN_KEY"
	if [ -s "$SRC/public-key.pem" ] && ! cmp -s "$tmp_pub" "$SRC/public-key.pem"; then
		# base-files copies the public key into /etc/apk/keys at package build
		# time; its stamp does not depend on the key file, so force a rebuild
		# instead of shipping an image that trusts the previous key.
		warn "signing key changed; forcing base-files to rebuild"
		rm -rf "$SRC"/build_dir/target-*/base-files-* 2>/dev/null || true
		rm -f "$SRC"/staging_dir/target-*/stamp/.base-files_installed* 2>/dev/null || true
	fi
	if [ ! -f "$SRC/private-key.pem" ] || ! cmp -s "$SIGN_KEY" "$SRC/private-key.pem"; then
		cp "$SIGN_KEY" "$SRC/private-key.pem"
	fi
	cp "$tmp_pub" "$SRC/public-key.pem"
	chmod 600 "$SRC/private-key.pem"
	rm -f "$tmp_pub"
fi

KEY_FP=$(key_fingerprint)
if [ -n "$KEY_FP" ]; then
	log "APK signing key fingerprint: $KEY_FP"
fi

# ------------------------------------------------------------------------ feeds
# A .feed file holds directives, one per line:
#   src-git  <name> <url>^<sha>     regular feed
#   src-link <name> <path>          local feed (offline)
#   src-pkg  <dir>  <url>^<sha> [subdir]
#                                   clone one package/subtree into package/<dir>
#                                   (for repos that scripts/feeds cannot index)
#   install  <pkg> [pkg...]         only install these packages from the feed
#   toolchain <script>              build-time helper, run --print-env before make
axis_feed_override() {
	case "$1" in
	modem) printf '%s\n' "${MODEM_FEED:-}" ;;
	wifi) printf '%s\n' "${WIFI_FEED:-}" ;;
	hw) printf '%s\n' "${HW_FEED:-}" ;;
	esac
}

feed_source_file() { # axis id -> file to read (variant file or an override)
	f=$(variant_feed "$1" "$2")
	ov=$(axis_feed_override "$1")
	if [ -n "$ov" ]; then
		t="$OUT/.feed-$1-$2"
		printf '%s\n' "$ov" > "$t"
		printf '%s\n' "$t"
		return 0
	fi
	[ -f "$f" ] && printf '%s\n' "$f"
}

# Legacy per-stack overrides.
if [ -n "${QMODEM_FEED:-}" ] && [ "$MODEM" = qmodem ]; then MODEM_FEED=$QMODEM_FEED; fi
if [ -n "${FIVEGMODEM_FEED:-}" ] && [ "$MODEM" = 5gmodem ]; then MODEM_FEED=$FIVEGMODEM_FEED; fi

# Everything any variant might clone, so leftovers can be dropped on a switch.
ALL_FEED_NAMES=""
ALL_PKG_DESTS=""
for axis in $AXES; do
	for id in $(axis_ids "$axis"); do
		f=$(variant_feed "$axis" "$id")
		[ -f "$f" ] || continue
		ALL_FEED_NAMES="$ALL_FEED_NAMES $(sed -n 's/^src-git[[:space:]]\{1,\}\([^[:space:]]*\).*/\1/p' "$f")"
		ALL_PKG_DESTS="$ALL_PKG_DESTS $(sed -n 's/^src-pkg[[:space:]]\{1,\}\([^[:space:]]*\).*/\1/p' "$f")"
	done
done

: > "$OUT/.feed-active-names"
: > "$OUT/.feed-active-dests"
: > "$OUT/.feed-install"
: > "$OUT/.feed-pins"
TOOLCHAIN_SCRIPTS=""

clone_pinned() { # url ref dest
	# Keep these local: clone_src_pkg() calls us and then still needs its own
	# relative $dest to append to .feed-active-dests.  Without "local" the
	# absolute clone path leaked into that file and the stale-package cleanup
	# immediately deleted the package that had just been fetched.
	local url=$1 ref=$2 dest=$3
	rm -rf "$dest"
	if git clone --depth 1 "$url" "$dest" >/dev/null 2>&1; then
		cur=$(git -C "$dest" rev-parse HEAD 2>/dev/null || true)
		[ "$cur" = "$ref" ] && return 0
		if git -C "$dest" fetch --depth 1 origin "$ref" >/dev/null 2>&1 && \
			git -C "$dest" checkout -q FETCH_HEAD 2>/dev/null && \
			[ "$(git -C "$dest" rev-parse HEAD 2>/dev/null || true)" = "$ref" ]; then
			return 0
		fi
	fi
	log "  git fetch failed, falling back to source tarball"
	gh=${url#https://github.com/}
	gh=${gh%.git}
	tarball="https://codeload.github.com/$gh/tar.gz/$ref"
	tmp="$OUT/.pkg.tar.gz"
	rm -rf "$dest"
	mkdir -p "$dest"
	got=0
	if command -v wget >/dev/null 2>&1; then
		wget -q -O "$tmp" "$tarball" && got=1
	elif command -v curl >/dev/null 2>&1; then
		curl -fsSL -o "$tmp" "$tarball" && got=1
	fi
	[ "$got" = 1 ] || return 1
	tar -xzf "$tmp" -C "$dest" --strip-components=1 || return 1
	rm -f "$tmp"
}

src_pkg_local() { # dir -> local checkout to copy from (offline builds)
	case "$1" in
	luci-app-mt5700) [ -n "${MT5700_SRC:-}" ] && { printf '%s\n' "$MT5700_SRC"; return 0; } ;;
	esac
	eval "v=\${$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')_SRC:-}"
	[ -n "$v" ] && printf '%s\n' "$v"
	return 0
}

clone_src_pkg() { # dir spec [subdir]
	local dest=$1 spec=$2 sub=${3:-}
	case "$spec" in
	*^*) ;;
	*) die "src-pkg $dest: the commit must be pinned with ^<sha>: $spec" ;;
	esac
	url=${spec%^*}
	ref=${spec##*^}
	[ -n "$url" ] && [ -n "$ref" ] || die "src-pkg $dest: bad spec '$spec'"

	target="$SRC/package/$dest"
	marker="$target/.c2000-src"
	want="$url $ref $sub"
	if [ -f "$marker" ] && [ "$(cat "$marker")" = "$want" ]; then
		log "  $dest already at $ref"
		printf '%s\n' "$dest" >> "$OUT/.feed-active-dests"
		return 0
	fi

	local_src=$(src_pkg_local "$dest")
	if [ -n "$local_src" ]; then
		[ -d "$local_src" ] || die "$dest: local source is not a directory: $local_src"
		log "  copying $dest from $local_src"
		rm -rf "$target"
		mkdir -p "$target"
		cp -a "$local_src/." "$target/"
	else
		if [ -n "$sub" ]; then
			tmp="$OUT/.src/$dest"
			clone_pinned "$url" "$ref" "$tmp" || die "could not fetch $url@$ref"
			[ -d "$tmp/$sub" ] || die "$dest: '$sub' not found in $url@$ref"
			rm -rf "$target"
			mkdir -p "$target"
			cp -a "$tmp/$sub/." "$target/"
			rm -rf "$tmp"
		else
			clone_pinned "$url" "$ref" "$target" || die "could not fetch $url@$ref"
		fi
	fi

	[ -f "$target/Makefile" ] || die "$dest: source is incomplete (no Makefile): $target"
	printf '%s\n' "$want" > "$marker"
	printf '%s\n' "$dest" >> "$OUT/.feed-active-dests"
	log "  $dest @ $ref ready"
}

cp "$REPO_DIR/configs/feeds.conf" feeds.conf

for sel in $SELECTED; do
	axis=${sel%%:*}
	id=${sel#*:}
	f=$(feed_source_file "$axis" "$id") || f=""
	[ -n "$f" ] || continue
	log "reading $axis/$id feed rules"
	install_list=""
	feed_names=""
	while IFS= read -r line || [ -n "$line" ]; do
		case "$line" in
		''|'#'*) continue ;;
		esac
		set -f
		set -- $line
		set +f
		case "$1" in
		src-git|src-link)
			[ -n "${2:-}" ] || die "$axis/$id: $1 needs a feed name"
			printf '%s\n' "$line" >> feeds.conf
			printf '%s\n' "$2" >> "$OUT/.feed-active-names"
			if [ "$1" = src-git ]; then
				case "${3:-}" in
				*^*) printf '%s %s\n' "$2" "${3##*^}" >> "$OUT/.feed-pins" ;;
				*) printf '%s\n' "$2" >> "$OUT/.feed-pins" ;;
				esac
			fi
			feed_names="$feed_names $2"
			;;
		src-pkg)
			[ -n "${2:-}" ] && [ -n "${3:-}" ] || \
				die "$axis/$id: src-pkg needs <dir> <url>^<sha> [subdir]"
			clone_src_pkg "$2" "$3" "${4:-}"
			;;
		install)
			shift
			[ $# -gt 0 ] || die "$axis/$id: install needs at least one package"
			install_list="$install_list $*"
			;;
		toolchain)
			[ -n "${2:-}" ] || die "$axis/$id: toolchain needs a script path"
			TOOLCHAIN_SCRIPTS="$TOOLCHAIN_SCRIPTS $REPO_DIR/$2"
			;;
		*)
			die "$axis/$id: unknown feed directive '$1'"
			;;
		esac
	done < "$f"
	[ -z "$install_list" ] || \
		for n in $feed_names; do
			printf '%s:%s\n' "$n" "$install_list" >> "$OUT/.feed-install"
		done
done

# Drop feeds and single-package clones that the current selection does not use,
# so switching stacks in a reused tree cannot leave stale packages in Kconfig.
for name in $ALL_FEED_NAMES; do
	[ -n "$name" ] || continue
	grep -qx "$name" "$OUT/.feed-active-names" && continue
	if [ -e "feeds/$name" ] || [ -L "feeds/$name" ] || [ -e "package/feeds/$name" ]; then
		log "dropping stale feed: $name"
		rm -rf "feeds/$name" "feeds/$name.index" "feeds/$name.targetindex" "package/feeds/$name"
	fi
done
for dest in $ALL_PKG_DESTS; do
	[ -n "$dest" ] || continue
	grep -qx "$dest" "$OUT/.feed-active-dests" && continue
	if [ -e "$SRC/package/$dest" ]; then
		log "dropping stale package: $dest"
		rm -rf "$SRC/package/$dest"
	fi
done

if [ ! -d feeds/packages ] || [ ! -d feeds/luci ]; then
	log "updating feeds"
	./scripts/feeds update -a || die "feeds update failed"
	log "installing feeds"
	./scripts/feeds install -a || die "feeds install failed"
fi

for name in $(cat "$OUT/.feed-active-names"); do
	[ -n "$name" ] || continue
	# A pinned src-git feed is only valid at the commit named in the variant
	# .feed file.  Reuse an existing checkout only when its HEAD matches the
	# pin; otherwise drop it so `scripts/feeds update` fetches the new pin.
	# Without this an updated .feed silently keeps using an older feed.
	if [ -e "feeds/$name" ] && [ -e "feeds/$name.index" ]; then
		pin=$(sed -n "s/^$name //p" "$OUT/.feed-pins" | head -n 1)
		if [ -n "$pin" ]; then
			cur=$(git -C "feeds/$name" rev-parse HEAD 2>/dev/null || true)
			[ "$cur" = "$pin" ] || {
				log "updating $name feed (${cur:-unknown} -> $pin)"
				rm -rf "feeds/$name" "feeds/$name.index" "feeds/$name.targetindex" \
					"feeds/$name.tmp" "package/feeds/$name"
			}
		fi
	fi
	if [ ! -e "feeds/$name" ] || [ ! -e "feeds/$name.index" ]; then
		log "updating $name feed"
		rm -rf "feeds/$name" "package/feeds/$name"
		./scripts/feeds update "$name" || die "feed update failed: $name"
	fi
	pkgs=$(sed -n "s/^$name://p" "$OUT/.feed-install" | tr '\n' ' ')
	log "installing $name packages"
	# shellcheck disable=SC2086
	if [ -n "$(printf '%s' "$pkgs" | tr -d ' ')" ]; then
		./scripts/feeds install -p "$name" $pkgs >/dev/null || die "feeds install failed: $name"
	else
		./scripts/feeds install -a -p "$name" >/dev/null || die "feeds install failed: $name"
	fi
done

# ------------------------------------------------------------ patch bookkeeping
# Patches are applied in place. $SRC/.board-state records them in application
# order so the next build can revert exactly the same set before applying a
# different variant's patches. Without that, a one-way patch stack would make
# `--with-pwmfan` (or any vendor-driver patch) impossible to undo.
PATCH_STATE=$SRC/.board-state
SRC_FILE_STATE=$SRC/.board-sourcefiles

reset_patches() {
	[ -f "$PATCH_STATE" ] || return 0
	log "reverting patches from the previous build"
	awk '{ a[NR] = $0 } END { for (i = NR; i > 0; i--) print a[i] }' "$PATCH_STATE" \
		> "$OUT/.patch-revert"
	while IFS= read -r p; do
		[ -n "$p" ] && [ -f "$p" ] || continue
		if git apply --reverse --check "$p" 2>/dev/null; then
			git apply --reverse "$p" || die "could not revert $p"
			log "  - $(basename "$p")"
		else
			warn "$(basename "$p") is recorded but no longer applies in reverse; leaving it"
		fi
	done < "$OUT/.patch-revert"
	: > "$PATCH_STATE"
}

# srcoverlay/<axis>/<id>/ contributes whole new files to the OpenWrt source
# tree (typically kernel patches or target files-<kver> sources).  Only new
# paths are allowed, and they are recorded so the next build can remove them
# before applying a different variant.  Patches are still the mechanism for
# modifying files that already exist in the tree.
reset_variant_files() {
	[ -f "$SRC_FILE_STATE" ] || return 0
	log "removing source files from the previous variant"
	while IFS= read -r rel; do
		[ -n "$rel" ] || continue
		if [ -f "$SRC/$rel" ]; then
			rm -f "$SRC/$rel"
			log "  - $rel"
		fi
	done < "$SRC_FILE_STATE"
	: > "$SRC_FILE_STATE"
}

# Keep a copy of every file in its pristine (unpatched) state, so a git-less
# source tree can still be reset without network (see scripts/reset-src.sh).
save_pristine() {
	for f in $(sed -n 's|^+++ b/||p' "$1"); do
		[ "$f" = /dev/null ] && continue
		[ -f "$f" ] || continue
		[ -f "$SRC/.c2000-pristine/$f" ] && continue
		mkdir -p "$SRC/.c2000-pristine/$(dirname "$f")"
		cp "$f" "$SRC/.c2000-pristine/$f"
	done
}

apply_patch() {
	p=$1
	[ -f "$p" ] || return 0
	if git apply --check "$p" 2>/dev/null; then
		save_pristine "$p"
		git apply "$p" || die "could not apply $p"
		log "  + $(basename "$p")"
	elif git apply --reverse --check "$p" 2>/dev/null; then
		log "  = $(basename "$p") (already applied)"
	else
		die "patch does not apply: $p
  The source tree at $SRC carries a patch set that no longer matches this
  revision of the repository. Run ./scripts/reset-src.sh (SRC=$SRC) or delete
  the tree and rebuild, then retry."
	fi
	printf '%s\n' "$p" >> "$PATCH_STATE"
}

reset_patches
reset_variant_files

# ----------------------------------------------------------------- board DTS
# The device trees are real files in this repository (not patches), so a variant
# only has to swap the Wi-Fi fragment. Copying is idempotent; the fan patch is
# applied on top afterwards and reverted by reset_patches on the next build.
install_dts() {
	dstdir="$SRC/target/linux/mediatek/dts"
	[ -d "$dstdir" ] || die "no device tree directory in $SRC (wrong source tree?)"
	log "installing board device trees"
	for f in "$REPO_DIR"/dts/*.dts; do
		[ -f "$f" ] || continue
		cp "$f" "$dstdir/"
		log "  $(basename "$f")"
	done
	frag="$REPO_DIR/dts/wifi-$WIFI.dtsi"
	[ -f "$frag" ] || die "no Wi-Fi device tree fragment for wifi=$WIFI: $frag"
	cp "$frag" "$dstdir/nradio-wifi.dtsi"
	log "  nradio-wifi.dtsi (from wifi-$WIFI.dtsi)"
}

install_dts

log "applying board patches"
for p in "$REPO_DIR"/patches/*.patch; do
	[ -f "$p" ] || continue
	apply_patch "$p"
done

for sel in $SELECTED; do
	axis=${sel%%:*}
	id=${sel#*:}
	pdir=$(variant_patches "$axis" "$id")
	[ -d "$pdir" ] || continue
	log "applying $axis/$id patches"
	for p in "$pdir"/*.patch; do
		[ -f "$p" ] || continue
		apply_patch "$p"
	done
done

install_variant_files() {
	: > "$SRC_FILE_STATE"
	for sel in $SELECTED; do
		axis=${sel%%:*}
		id=${sel#*:}
		d=$(variant_srcoverlay "$axis" "$id")
		[ -d "$d" ] || continue
		log "installing $axis/$id source-tree files"
		list="$OUT/.srcoverlay-$axis-$id"
		find "$d" -type f -print > "$list"
		while IFS= read -r f; do
			[ -n "$f" ] || continue
			rel=${f#"$d"/}
			dest="$SRC/$rel"
			if [ -e "$dest" ]; then
				die "$axis/$id: source overlay would overwrite an existing tree path: $rel"
			fi
			mkdir -p "$(dirname "$dest")"
			cp "$f" "$dest"
			printf '%s\n' "$rel" >> "$SRC_FILE_STATE"
			log "  + $rel"
		done < "$list"
	done
}

install_variant_files

# ---------------------------------------------------------------- rootfs overlay
log "installing rootfs overlay"
rm -rf files
mkdir -p files
cp -a "$REPO_DIR/overlay/base/." files/
for sel in $SELECTED; do
	axis=${sel%%:*}
	id=${sel#*:}
	d=$(variant_overlay "$axis" "$id")
	[ -d "$d" ] || continue
	cp -a "$d/." files/
	log "  + overlay/$axis/$id"
done
{
	printf '# written by scripts/build.sh - identifies the running image\n'
	printf 'label=%s\n' "$LABEL"
	printf 'modem=%s\n' "$MODEM"
	printf 'wifi=%s\n' "$WIFI"
	printf 'hw=%s\n' "${HW:-none}"
	printf 'ref=%s\n' "$REF"
	printf 'imagesrc=https://github.com/immortalwrt/immortalwrt@%s\n' "$REF"
} > files/etc/c2000-variant

# ----------------------------------------------------------------- kernel config
# Optional per-variant fragment for target/linux/mediatek/filogic/config-6.12.
# Blocks are marked so a later build with another variant can strip them.
apply_kconf() {
	kf="$SRC/target/linux/mediatek/filogic/config-6.12"
	[ -f "$kf" ] || return 0
	tmp="$OUT/.kconf"
	awk '/^# >>> c2000 variant /{skip=1;next} /^# <<< c2000 variant /{skip=0;next} !skip' \
		"$kf" > "$tmp"
	any=0
	for sel in $SELECTED; do
		axis=${sel%%:*}
		id=${sel#*:}
		f=$(variant_kconf "$axis" "$id")
		[ -f "$f" ] || continue
		{
			printf '# >>> c2000 variant %s\n' "$sel"
			cat "$f"
			printf '# <<< c2000 variant %s\n' "$sel"
		} >> "$tmp"
		any=1
	done
	if [ "$any" = 0 ] && cmp -s "$tmp" "$kf"; then
		return 0
	fi
	if ! cmp -s "$tmp" "$kf"; then
		log "updating target kernel config"
		cat "$tmp" > "$kf"
	fi
	return 0
}

apply_kconf

# ----------------------------------------------------------------------- config
config_packages() { # config fragment -> CONFIG_* symbols it enables
	sed -n 's/^\(CONFIG_[A-Za-z0-9_.+-]*\)=y$/\1/p' "$1"
}

log "writing .config"
cp "$REPO_DIR/configs/config" .config
# 1. force off every package of the variants that were not selected; generated
#    instead of hand-maintained so a new variant cannot forget its siblings.
for axis in $AXES; do
	for id in $(axis_ids "$axis"); do
		case " $SELECTED " in
		*" $axis:$id "*) continue ;;
		esac
		for sym in $(config_packages "$(variant_config "$axis" "$id")"); do
			printf '# %s is not set\n' "$sym"
		done
	done
done >> .config
# 2. enable the selected variants (after the negative lines, so they win)
for sel in $SELECTED; do
	axis=${sel%%:*}
	id=${sel#*:}
	cat "$(variant_config "$axis" "$id")" >> .config
done
# 3. optional: select every kernel module package.  ALL_KMODS makes each kmod
#    default to =m; the image still installs only the packages it lists, so this
#    grows the package set (and the kmods feed) but not the image.
if [ "$ALL_KMODS" = 1 ]; then
	log "enabling every kernel module package (CONFIG_ALL_KMODS)"
	# configs/config is a full config: it lists most kmods as "not set", and an
	# explicit n wins over the ALL_KMODS default m.  Drop those negative kmod
	# lines (including the ones generated for non-selected variants) so
	# defconfig can select every buildable module.
	sed -i '/^# CONFIG_PACKAGE_kmod-.* is not set$/d; /^CONFIG_PACKAGE_kmod-.*=n$/d' .config
	printf 'CONFIG_ALL_KMODS=y\n' >> .config
fi
make -s defconfig >/dev/null

# ------------------------------------------------------------------- verify
verify_config() {
	bad=0
	# Negative check: a package that belongs to a non-selected sibling must
	# not be enabled.  A selected variant may legitimately reuse the same
	# package as a sibling (wifi/mt76hnat builds on the mt76 driver stack),
	# so symbols that the selected variants declare themselves are exempt.
	selected_syms=""
	for sel in $SELECTED; do
		axis=${sel%%:*}
		id=${sel#*:}
		selected_syms="$selected_syms $(config_packages "$(variant_config "$axis" "$id")" | tr '\n' ' ')"
	done
	for sel in $SELECTED; do
		axis=${sel%%:*}
		id=${sel#*:}
		f=$(variant_config "$axis" "$id")
		for sym in $(config_packages "$f"); do
			if ! grep -Fqx "$sym=y" .config; then
				printf '  missing %s (required by %s)\n' "$sym" "$axis/$id" >&2
				bad=1
			fi
		done
	done
	for axis in $AXES; do
		for id in $(axis_ids "$axis"); do
			case " $SELECTED " in
			*" $axis:$id "*) continue ;;
			esac
			for sym in $(config_packages "$(variant_config "$axis" "$id")"); do
				case " $selected_syms " in
				*" $sym "*) continue ;;
				esac
				if grep -Fqx "$sym=y" .config; then
					printf '  conflict %s (belongs to %s/%s)\n' "$sym" "$axis" "$id" >&2
					bad=1
				fi
			done
		done
	done
	[ "$bad" = 0 ] || die "variant verification failed for modem=$MODEM wifi=$WIFI hw=${HW:-none}"
}

log "verifying package selection"
verify_config

if [ "$ALL_KMODS" = 1 ]; then
	grep -Fqx 'CONFIG_ALL_KMODS=y' .config || \
		die "CONFIG_ALL_KMODS=y did not survive defconfig"
	log "kernel module packages selected: $(grep -c '^CONFIG_PACKAGE_kmod-.*=[my]$' .config)"
fi

# --------------------------------------------------------------------- stamp
# stage=prepare means "the tree is configured but nothing was compiled yet";
# scripts/make-sd-image.sh refuses to pack an image from such a tree, because
# build_dir/ would still hold the rootfs of the previous variant.
stamp() { # stage
	{
		printf '# written by scripts/build.sh; read by scripts/make-sd-image.sh\n'
		printf 'stage=%s\n' "$1"
		printf 'label=%s\n' "$LABEL"
		printf 'modem=%s\n' "$MODEM"
		printf 'wifi=%s\n' "$WIFI"
		printf 'hw=%s\n' "${HW:-}"
		printf 'ref=%s\n' "$REF"
		printf 'src=%s\n' "$SRC"
		printf 'all_kmods=%s\n' "$ALL_KMODS"
		printf 'kernel_partition_size_spec=%s\n' "$KERNEL_PARTITION_SIZE"
		printf 'sign_key_fingerprint=%s\n' "$(key_fingerprint)"
		printf 'config_sha256=%s\n' "$(sha256sum .config | cut -d' ' -f1)"
		printf 'time=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	} > "$OUT/build-info.txt"
}

stamp prepare

if [ "$PREPARE_ONLY" = 1 ]; then
	log "prepare-only: variants resolved and verified, stopping before compile"
	log "  next: make -j$JOBS      (or scripts/build.sh without --prepare-only)"
	exit 0
fi

# -------------------------------------------------------------------- toolchain
for script in $TOOLCHAIN_SCRIPTS; do
	[ -f "$script" ] || die "toolchain helper not found: $script"
	log "preparing toolchain: ${script##*/}"
	envs=$(SRC="$SRC" TC_DIR="${MT5700_TC:-}" "$script" --print-env) || \
		die "toolchain helper failed: $script"
	eval "$envs"
done

# ------------------------------------------------------------------------ build
# pkgconf escapes non-ASCII bytes in -I/-L output with backslashes. When the
# build tree lives under a non-ASCII path (the workspace uses ~/桌面), those
# paths become invalid and host tools such as erofs-utils fail to configure.
# Wrap pkg-config to undo that escaping; PKG_CONFIG is a command-line variable
# so it also reaches every package build.
MAKE_PKG_CONFIG=
if printf '%s' "$SRC" | LC_ALL=C grep -q '[^ -~]'; then
	log "build path contains non-ASCII characters; installing pkg-config wrapper"
	make -j"$JOBS" tools/pkgconf/compile >/dev/null 2>&1 || \
		die "could not build host pkgconf"
	PKG_CONFIG_WRAPPER="$OUT/.pkg-config-utf8"
	sed "s|@SRC@|$SRC|" > "$PKG_CONFIG_WRAPPER" <<'EOF'
#!/bin/sh
out=$("@SRC@/staging_dir/host/bin/pkg-config" "$@"); st=$?
if [ -n "$out" ]; then
	printf '%s\n' "$out" | perl -pe 's/\\([\x80-\xff])/$1/g'
fi
exit $st
EOF
	chmod 0755 "$PKG_CONFIG_WRAPPER"
	MAKE_PKG_CONFIG="PKG_CONFIG=$PKG_CONFIG_WRAPPER"
fi

log "downloading sources"
# shellcheck disable=SC2086
make -j"$JOBS" $MAKE_PKG_CONFIG download >/dev/null 2>&1 || \
	log "  (download had errors, build may retry)"

log "building firmware with -j$JOBS (this takes a while)"
# shellcheck disable=SC2086
make -j"$JOBS" $MAKE_PKG_CONFIG || die "build failed"

# This board is SD-only: no standard OpenWrt target image is built.  The SD
# kernel FIT and rootfs are assembled later by scripts/make-sd-image.sh.
stamp build

if [ "$ALL_KMODS" = 1 ]; then
	sign_key="$SRC/private-key.pem"
	sign_pub="$SRC/public-key.pem"
	[ -s "$sign_key" ] || \
		die "ALL_KMODS=1 but no APK signing key in $SRC (pass SIGN_KEY=...)"
	[ -s "$sign_pub" ] || die "ALL_KMODS=1 but $SRC/public-key.pem is missing"
	SRC="$SRC" OUT="$OUT" LABEL="$LABEL" VERSION="$VERSION" \
		SIGN_KEY="$sign_key" SIGN_PUB="$sign_pub" \
		"$REPO_DIR/scripts/make-kmods.sh"
fi

if [ "$FIRMWARE_ONLY" = 1 ]; then
	log "firmware build done: kernel and rootfs in $SRC"
	exit 0
fi

# --------------------------------------------------------------------- SD image
IMG_NAME=${IMG_NAME:-nradio_c2000-max-SD_$VERSION-$LABEL.img}
SYSUPGRADE=${SYSUPGRADE:-1}
SRC="$SRC" OUT="$OUT" MODEM="$MODEM" WIFI="$WIFI" LABEL="$LABEL" IMG_NAME="$IMG_NAME" \
	KERNEL_PARTITION_SIZE="$KERNEL_PARTITION_SIZE" SYSUPGRADE="$SYSUPGRADE" \
	"$REPO_DIR/scripts/make-sd-image.sh"

if [ "$SYSUPGRADE" != 0 ]; then
	log "SD sysupgrade package(s):"
	ls -l "$OUT"/*sysupgrade.tar 2>/dev/null || log "  (none)"
fi

if [ "$ALL_KMODS" = 1 ]; then
	log "signed kernel module feed(s):"
	ls -l "$OUT"/*kmods*.tar.gz* 2>/dev/null || log "  (none)"
fi
