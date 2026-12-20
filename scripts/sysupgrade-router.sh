#!/bin/sh
# Upload a sysupgrade image over SSH, run sysupgrade, and wait for the device
# to reboot and accept SSH again.
#
#   scripts/sysupgrade-router.sh [image]
#
# Without an image, the newest out/*-sysupgrade.tar is used.  The image is
# streamed over the SSH connection (no scp/sftp-server needed on the target),
# its sha256 is checked on both ends, `sysupgrade -T` must accept it, and then
# `sysupgrade` is started.  The script waits for a new boot_id with a low
# uptime before reporting the result, so it is safe to run over the router's
# own network: it keeps polling while the reboot cuts the connection.
#
# Environment:
#   ROUTER_HOST   target host            (default: 192.168.1.1)
#   ROUTER_PORT   SSH port               (default: 22)
#   ROUTER_USER   SSH user               (default: root)
#   ROUTER_PASS   SSH password           (default: empty; needs sshpass)
#   UPGRADE_ARGS  extra sysupgrade args  (default: empty; e.g. "-n" resets config)
#   WAIT_PING     address the target must be able to ping after boot
#                 (optional, e.g. 223.5.5.5; skipped when empty)
#   TIMEOUT       reboot wait in seconds (default: 300)
#
# SSH keys are tried first; if they do not authenticate, sshpass with
# ROUTER_PASS is used.
set -eu

REPO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${OUT:-$REPO_DIR/out}
HOST=${ROUTER_HOST:-192.168.1.1}
PORT=${ROUTER_PORT:-22}
USER=${ROUTER_USER:-root}
PASS=${ROUTER_PASS:-}
UPGRADE_ARGS=${UPGRADE_ARGS:-}
WAIT_PING=${WAIT_PING:-}
TIMEOUT=${TIMEOUT:-300}
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR -o ServerAliveInterval=5 -o ServerAliveCountMax=3"

usage() {
	sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'
	exit 0
}

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

case "${1:-}" in
-h|--help) usage ;;
esac

TAR=${1:-}
if [ -z "$TAR" ]; then
	# shellcheck disable=SC2086
	TAR=$(ls -1t "$OUT"/*-sysupgrade.tar 2>/dev/null | head -n1 || true)
	[ -n "$TAR" ] || die "no *-sysupgrade.tar in $OUT; pass an image path"
fi
[ -f "$TAR" ] || die "upgrade image not found: $TAR"

# Prefer SSH key/agent auth; fall back to password auth via sshpass.
if ssh $SSH_OPTS -o BatchMode=yes -p "$PORT" "$USER@$HOST" true 2>/dev/null; then
	rsh() { ssh $SSH_OPTS -p "$PORT" "$USER@$HOST" "$@"; }
else
	command -v sshpass >/dev/null 2>&1 || \
		die "SSH authentication failed and sshpass is not installed"
	rsh() { sshpass -p "$PASS" ssh $SSH_OPTS -p "$PORT" "$USER@$HOST" "$@"; }
fi

log "waiting for $HOST:$PORT"
i=0
until rsh true 2>/dev/null; do
	i=$((i + 1))
	[ "$i" -le 30 ] || die "$HOST:$PORT is not reachable via SSH"
	sleep 2
done

before_uptime=$(rsh 'cut -d. -f1 /proc/uptime')
before_kernel=$(rsh 'uname -r')
before_boot=$(rsh 'cat /proc/sys/kernel/random/boot_id')
local_sha=$(sha256sum "$TAR" | cut -d' ' -f1)
log "target up ${before_uptime}s (kernel $before_kernel); uploading $(basename "$TAR")"

remote="/tmp/$(basename "$TAR")"
# Stream the image over ssh: scp would require sftp-server, which minimal
# dropbear targets often do not ship.
rsh "cat > '$remote'" < "$TAR"
remote_sha=$(rsh "sha256sum '$remote'" | cut -d' ' -f1)
[ "$local_sha" = "$remote_sha" ] || die "upload checksum mismatch ($local_sha != $remote_sha)"
log "upload verified: sha256 $local_sha"

rsh "sysupgrade -T '$remote'" || die "target rejected the image"
log "image check passed; starting sysupgrade ${UPGRADE_ARGS:-(keep config)}"

# The SSH connection drops while the target reboots; that is expected.
# ServerAliveInterval/CountMax bound how long this call can linger.
rsh "sysupgrade $UPGRADE_ARGS '$remote'" >/dev/null 2>&1 || true

log "waiting for reboot (timeout ${TIMEOUT}s)"
start=$(date +%s)
while :; do
	elapsed=$(( $(date +%s) - start ))
	[ "$elapsed" -lt "$TIMEOUT" ] || die "target did not come back within ${TIMEOUT}s"
	sleep 3
	rsh true 2>/dev/null || continue
	up=$(rsh 'cut -d. -f1 /proc/uptime' 2>/dev/null || echo 99999)
	bid=$(rsh 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
	if [ "$bid" != "$before_boot" ] && [ "$up" -lt 120 ]; then
		break
	fi
done
log "target rebooted: new boot_id, uptime ${up}s"

if [ -n "$WAIT_PING" ]; then
	log "waiting for network: target ping $WAIT_PING"
	i=0
	until rsh "ping -c 1 -W 2 $WAIT_PING >/dev/null 2>&1"; do
		i=$((i + 1))
		[ "$i" -le 40 ] || die "target rebooted but cannot ping $WAIT_PING"
		sleep 3
	done
	log "target can reach $WAIT_PING"
fi

status=$(rsh '
	echo "kernel: $(uname -r)"
	echo "model: $(cat /tmp/sysinfo/model 2>/dev/null || true)"
	echo "board: $(cat /tmp/sysinfo/board_name 2>/dev/null || true)"
	echo "uptime: $(cut -d. -f1 /proc/uptime)s"
	echo "ipv4: $(ip -4 addr show 2>/dev/null | awk "/inet /{print \$2}" | tr "\n" " ")"
')
printf '%s\n' "$status"
log "upgrade finished"
