#!/bin/sh
# Package the kernel modules of a finished build into a signed APK feed.
#
# scripts/build.sh calls this automatically when ALL_KMODS=1, after the
# firmware has been compiled and before the SD image is assembled.  It can also
# be run by hand against an existing build tree:
#
#   SRC=/path/to/immortalwrt OUT=out LABEL=qmodem \
#     SIGN_KEY=/path/key.pem scripts/make-kmods.sh
#
# The feed layout is the one apk expects: every kmod-*.apk (plus the matching
# kernel-*.apk) next to a signed packages.adb, an index.json for tooling, the
# public key and a README.  Each .apk is signed individually and the index is
# signed again, so both `apk verify <pkg>` and `apk update` can check it.
#
# Outputs (in $OUT):
#   nradio_c2000-max-kmods_<version>-<label>-<kernel>.tar.gz
#   nradio_c2000-max-kmods_<version>-<label>-<kernel>.tar.gz.sig   (detached SHA-256)
#   apk-signing-public-key.pem
#   kmods-info.txt
set -eu

SRC=${SRC:?SRC is required}
OUT=${OUT:?OUT is required}
LABEL=${LABEL:-qmodem}
VERSION=${VERSION:-25.12}
SIGN_KEY=${SIGN_KEY:-}
SIGN_PUB=${SIGN_PUB:-}
ARCH=${ARCH:-aarch64_cortex-a53}
PKGDIR=${PKGDIR:-$SRC/bin/targets/mediatek/filogic/packages}
FEEDDIR=${FEEDDIR:-$SRC/bin/packages/$ARCH}
HOST_APK=${HOST_APK:-$SRC/staging_dir/host/bin/apk}
MAKE_INDEX=${MAKE_INDEX:-$SRC/scripts/make-index-json.py}

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ -d "$PKGDIR" ] || die "package directory not found: $PKGDIR"
[ -x "$HOST_APK" ] || die "host apk not found: $HOST_APK (build the firmware first)"
[ -s "$SIGN_KEY" ] || die "SIGN_KEY is not a readable file: $SIGN_KEY"
[ -s "$SIGN_PUB" ] || die "SIGN_PUB is not a readable file: $SIGN_PUB"
[ -f "$MAKE_INDEX" ] || die "make-index-json.py not found: $MAKE_INDEX"

# ---------------------------------------------------------------- kernel version
# bin/targets/.../packages/kernel-<linux>~<vermagic>-r<release>.apk maps to the
# feed directory name <linux>-<release>-<vermagic> used by include/feeds.mk.
kfile=$(ls "$PKGDIR"/kernel-*.apk 2>/dev/null | head -n1 || true)
[ -n "$kfile" ] || die "no kernel-*.apk in $PKGDIR (was ALL_KMODS enabled?)"
kbase=${kfile##*/}
kbase=${kbase%.apk}
kbase=${kbase#kernel-}
case "$kbase" in
*-r*) ;;
*) die "unexpected kernel package version: $kbase" ;;
esac
krel=${kbase##*-r}
kver_part=${kbase%-r*}
klinux=${kver_part%%~*}
kvermagic=${kver_part#*~}
[ "$kvermagic" != "$kver_part" ] || die "unexpected kernel package version: $kbase"
KVER="$klinux-$krel-$kvermagic"

found=$(find "$PKGDIR" "$FEEDDIR" -maxdepth 2 -name 'kmod-*.apk' 2>/dev/null | head -n1 || true)
[ -n "$found" ] || die "no kmod-*.apk in $PKGDIR (was ALL_KMODS enabled?)"

# --------------------------------------------------------------------- workspace
work="$OUT/.kmods-$LABEL"
keydir="$OUT/.kmods-keys-$LABEL"
stage="$OUT/.kmods-stage-$LABEL"
top="nradio_c2000-max-kmods_$VERSION-$LABEL-$KVER"
name="$top.tar.gz"
rm -rf "$work" "$keydir" "$stage"
mkdir -p "$work" "$keydir" "$stage/$top"
cp "$SIGN_PUB" "$keydir/public-key.pem"

# Kernel modules normally land in the target package dir; per-feed repos
# (CONFIG_PER_FEED_REPO) can also hold some, so pick those up too.
for d in "$PKGDIR" "$FEEDDIR" "$FEEDDIR"/*; do
	[ -d "$d" ] || continue
	for p in "$d"/kmod-*.apk; do
		[ -f "$p" ] || continue
		cp "$p" "$work"/
	done
done
cp "$kfile" "$work"/
count=$(ls "$work"/*.apk | wc -l)
log "signing $count package(s) (kmods + kernel) for kernel $KVER"

# ------------------------------------------------------------- sign each package
# apk 3.0.5's adbsign only signs the first file when several are passed (it
# still exits 0), so sign one package per invocation and verify it right away.
for p in "$work"/*.apk; do
	if ! out=$("$HOST_APK" --allow-untrusted adbsign \
			--sign-key "$SIGN_KEY" --reset-signatures "$p" 2>&1); then
		printf '%s\n' "$out" >&2
		die "apk adbsign failed: $p"
	fi
	if ! out=$("$HOST_APK" --keys-dir "$keydir" verify "$p" 2>&1); then
		printf '%s\n' "$out" >&2
		die "apk verify failed: $p"
	fi
	case "$out" in
	*UNTRUSTED*|*"BAD signature"*)
		printf '%s\n' "$out" >&2
		die "package is not signed by the build key: $p"
		;;
	esac
done

# --------------------------------------------------------------- sign the index
if ! out=$(cd "$work" && "$HOST_APK" mkndx \
		--root "$SRC" --keys-dir "$keydir" --allow-untrusted \
		--sign "$SIGN_KEY" --output packages.adb *.apk 2>&1); then
	printf '%s\n' "$out" >&2
	die "apk mkndx failed"
fi

if ! out=$("$HOST_APK" --keys-dir "$keydir" adbdump "$work/packages.adb" 2>&1); then
	printf '%s\n' "$out" >&2
	die "could not read $work/packages.adb"
fi
case "$out" in
*"UNTRUSTED signature"*) die "packages.adb is not signed by the build key" ;;
esac

# index.json is for the release tooling / ASU-style consumers; apk itself only
# reads packages.adb.
"$HOST_APK" adbdump --format json "$work/packages.adb" > "$work/.adb.json"
python3 "$MAKE_INDEX" -f apk -a "$ARCH" "$work/.adb.json" > "$work/index.json"
rm -f "$work/.adb.json"

cp "$SIGN_PUB" "$work/public-key.pem"
(cd "$work" && sha256sum ./*.apk packages.adb index.json public-key.pem > SHA256SUMS)

fp=$(openssl pkey -pubin -in "$SIGN_PUB" -outform DER | sha256sum | cut -d' ' -f1)
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cat > "$work/README.txt" <<EOF
NRadio C2000-MAX / ImmortalWrt $VERSION kernel modules
======================================================

kernel:       $KVER
built from:   modem=$LABEL
packages:     $count
signing key:  $fp (SHA-256 of the DER-encoded public key)
built at:     $built

Every .apk in this directory is signed with the APK key used for this build,
and packages.adb carries the index signature.  public-key.pem is the matching
public key: it is already installed in the image of the same release at
/etc/apk/keys/public-key.pem.  The private key is not included in this archive;
CI discards it after signing.

Each variant is built with its own ephemeral signing key, so use this feed
with the image of the same variant (modem=$LABEL) from the same release.

Install on the router
---------------------
1. Serve this directory over HTTP, or copy it to /www/kmods on the router.
2. Add the index URL as a custom feed:
     echo "http://<host>/<this-dir>/packages.adb" \\
       >> /etc/apk/repositories.d/customfeeds.list
3. apk update
4. apk add kmod-...

Checks
------
  sha256sum -c SHA256SUMS
  apk verify --keys-dir /etc/apk/keys <file>.apk
  apk adbdump --keys-dir /etc/apk/keys packages.adb   # must not say UNTRUSTED
EOF

cp -a "$work"/. "$stage/$top"/
tar --sort=name --mtime="@${SOURCE_DATE_EPOCH:-$(date +%s)}" \
	--owner=0 --group=0 --numeric-owner \
	-C "$stage" -czf "$OUT/$name" "$top"
tar tzf "$OUT/$name" >/dev/null || die "the generated archive is not readable"

openssl dgst -sha256 -sign "$SIGN_KEY" -out "$OUT/$name.sig" "$OUT/$name"
openssl dgst -sha256 -verify "$SIGN_PUB" -signature "$OUT/$name.sig" \
	"$OUT/$name" >/dev/null || die "the detached signature does not verify"

cp "$SIGN_PUB" "$OUT/apk-signing-public-key.pem"
cat > "$OUT/kmods-info.txt" <<EOF
label=$LABEL
version=$VERSION
kernel=$KVER
packages=$count
key_fingerprint=$fp
archive=$name
time=$built
EOF

rm -rf "$work" "$keydir" "$stage"

log "kmods feed: $OUT/$name ($count packages, kernel $KVER)"
log "signature:  $OUT/$name.sig"
log "public key: $OUT/apk-signing-public-key.pem (SHA256 $fp)"
