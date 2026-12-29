#!/bin/sh
# Prepare the Rust side of the luci-app-mt5700 build.
#
# The backend is an aarch64 musl static binary:
#   * rustc links it with rust-lld + Rust's self-contained musl libc
#     (crt + libc.a + libunwind.a), so no zig and no external libc are needed;
#   * a few dependencies (ring) compile C/assembly, so cc-rs still needs a
#     target C compiler. We reuse the OpenWrt aarch64-musl gcc that the
#     firmware build produces in staging_dir/toolchain-*/bin.
#
# This script:
#   * installs the aarch64-unknown-linux-musl rustup target if missing
#   * writes build/toolchain/{ld.lld,cross-cc,cross-ar,cross-ranlib}
#
# The wrappers resolve the OpenWrt toolchain at call time (it does not exist
# yet when build.sh starts on a clean tree). Everything lives in
# build/toolchain (gitignored) and is removed by `make clean`.
#
# Usage:
#   SRC=/path/to/immortalwrt TC_DIR=/path ./scripts/mt5700-toolchain.sh
#   SRC=/path/to/immortalwrt ./scripts/mt5700-toolchain.sh --print-env
#
# build.sh runs it with --print-env and evals the output (export lines) before
# calling make, so the wrapper paths reach cargo/cc-rs.
set -eu

PRINT_ENV=0
case "${1:-}" in
--print-env) PRINT_ENV=1 ;;
esac

# In --print-env mode stdout must contain only the export lines that build.sh
# evals. rustup prints its install summary to stdout, so send everything else
# (including diagnostics from helper commands) to stderr.
if [ "$PRINT_ENV" = 1 ]; then
	exec 3>&1 1>&2
fi

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC=${SRC:-$REPO_DIR/build/immortalwrt}
TC_DIR=${TC_DIR:-$REPO_DIR/build/toolchain}
RUST_TARGET=${RUST_TARGET:-aarch64-unknown-linux-musl}

log() {
	if [ "$PRINT_ENV" = 1 ]; then
		printf '\033[1;32m==>\033[0m %s\n' "$*" >&2
	else
		printf '\033[1;32m==>\033[0m %s\n' "$*"
	fi
}
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

mkdir -p "$TC_DIR"

# --------------------------------------------------------------------- rust
command -v rustc >/dev/null 2>&1 && command -v cargo >/dev/null 2>&1 || \
	die "cargo/rustc not found; install a Rust toolchain (https://rustup.rs)"

# Upstream pins its Rust channel in src/rust/rust-toolchain.toml.  Honor it
# here: install that toolchain if needed, and select it for every rustup/rustc
# call below so the musl std target is added to the toolchain cargo will use.
TOOLCHAIN_FILE="$SRC/package/luci-app-mt5700/src/rust/rust-toolchain.toml"
RUST_TOOLCHAIN=${RUST_TOOLCHAIN:-}
if [ -z "$RUST_TOOLCHAIN" ] && [ -f "$TOOLCHAIN_FILE" ]; then
	RUST_TOOLCHAIN=$(sed -n 's/^channel = "\(.*\)"/\1/p' "$TOOLCHAIN_FILE" | head -n 1)
fi
if [ -n "$RUST_TOOLCHAIN" ]; then
	if ! rustup toolchain list 2>/dev/null | grep -q "^${RUST_TOOLCHAIN}"; then
		log "installing Rust toolchain $RUST_TOOLCHAIN (from rust-toolchain.toml)"
		if ! rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal; then
			log "  retrying through the rsproxy mirror"
			RUSTUP_DIST_SERVER=https://rsproxy.cn \
			RUSTUP_UPDATE_ROOT=https://rsproxy.cn/rustup \
				rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal || \
				die "could not install Rust toolchain $RUST_TOOLCHAIN (network?)"
		fi
	fi
	export RUSTUP_TOOLCHAIN="$RUST_TOOLCHAIN"
fi

if ! rustup target list --installed 2>/dev/null | grep -qx "$RUST_TARGET"; then
	if command -v rustup >/dev/null 2>&1; then
		log "adding Rust target $RUST_TARGET"
		if ! rustup target add "$RUST_TARGET"; then
			log "  retrying through the rsproxy mirror"
			RUSTUP_DIST_SERVER=https://rsproxy.cn \
			RUSTUP_UPDATE_ROOT=https://rsproxy.cn/rustup \
				rustup target add "$RUST_TARGET" || \
				die "could not install $RUST_TARGET (network?)"
		fi
	else
		die "Rust target $RUST_TARGET is not installed and rustup is unavailable"
	fi
fi

SYSROOT=$(rustc --print sysroot)
[ -d "$SYSROOT/lib/rustlib/$RUST_TARGET/lib" ] || \
	die "Rust target $RUST_TARGET is missing from $SYSROOT"
[ -f "$SYSROOT/lib/rustlib/$RUST_TARGET/lib/self-contained/libc.a" ] || \
	die "Rust's self-contained musl libc is missing for $RUST_TARGET"

# rust-lld is shipped in the *host* rustlib directory.
HOST=$(rustc -vV | sed -n 's/^host: //p')
LLD="$SYSROOT/lib/rustlib/$HOST/bin/rust-lld"
if [ ! -x "$LLD" ]; then
	LLD=$(command -v rust-lld || true)
fi
[ -x "$LLD" ] || die "rust-lld not found; a full rustup toolchain is required"

# ---------------------------------------------------------------- linker
# rust-lld is a multi-call binary: it only selects the GNU driver when argv[0]
# is "ld.lld" (or when -flavor gnu is passed). A symlink with the right name
# lets rustc detect the linker flavor automatically and add -flavor gnu.
ln -sf "$LLD" "$TC_DIR/ld.lld"
rm -f "$TC_DIR/linker"

# ------------------------------------------------------------ target C compiler
# cc-rs (used by ring) compiles C/assembly for the target. Point it at the
# OpenWrt cross gcc; the wrapper searches staging_dir at call time.
cat > "$TC_DIR/cross-cc" <<EOF
#!/bin/sh
for d in "$SRC"/staging_dir/toolchain-*/bin; do
	[ -x "\$d/aarch64-openwrt-linux-musl-gcc" ] && \\
		exec "\$d/aarch64-openwrt-linux-musl-gcc" "\$@"
done
echo "mt5700: OpenWrt aarch64 musl gcc not found under $SRC/staging_dir" >&2
exit 1
EOF
chmod 0755 "$TC_DIR/cross-cc"

cat > "$TC_DIR/cross-ar" <<EOF
#!/bin/sh
for d in "$SRC"/staging_dir/toolchain-*/bin; do
	for a in aarch64-openwrt-linux-musl-gcc-ar aarch64-openwrt-linux-musl-ar; do
		[ -x "\$d/\$a" ] && exec "\$d/\$a" "\$@"
	done
done
echo "mt5700: OpenWrt aarch64 ar not found under $SRC/staging_dir" >&2
exit 1
EOF
chmod 0755 "$TC_DIR/cross-ar"

cat > "$TC_DIR/cross-ranlib" <<EOF
#!/bin/sh
for d in "$SRC"/staging_dir/toolchain-*/bin; do
	for a in aarch64-openwrt-linux-musl-gcc-ranlib aarch64-openwrt-linux-musl-ranlib; do
		[ -x "\$d/\$a" ] && exec "\$d/\$a" "\$@"
	done
done
# ranlib is optional for some toolchains; fall back to ar s
exec "$TC_DIR/cross-ar" s "\$@"
EOF
chmod 0755 "$TC_DIR/cross-ranlib"

log "toolchain ready: $TC_DIR"
log "  linker: $TC_DIR/ld.lld -> $LLD"
log "  target cc: $TC_DIR/cross-cc (OpenWrt aarch64 musl gcc)"

if [ "$PRINT_ENV" = 1 ]; then
	cat >&3 <<EOF
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="$TC_DIR/ld.lld"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C link-self-contained=yes"
export CC_aarch64_unknown_linux_musl="$TC_DIR/cross-cc"
export AR_aarch64_unknown_linux_musl="$TC_DIR/cross-ar"
export RANLIB_aarch64_unknown_linux_musl="$TC_DIR/cross-ranlib"
EOF
	if [ -n "$RUST_TOOLCHAIN" ]; then
		printf 'export RUSTUP_TOOLCHAIN="%s"\n' "$RUST_TOOLCHAIN" >&3
	fi
fi
