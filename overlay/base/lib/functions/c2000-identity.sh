#!/bin/sh
# c2000-identity.sh - derive this unit's network identity from bdinfo.
#
# The vendor Factory partition has no valid per-band MAC, and the
# u-boot-env ethaddr belongs to U-Boot only.  The single per-unit
# identity is fac_mac in the SPI NOR bdinfo partition, which is also
# what the vendor firmware uses for the LAN and Wi-Fi MACs.  An image
# built from this repository must not ship one unit's values, so the
# first-boot scripts call these helpers to read bdinfo, derive the
# LAN/Wi-Fi MACs, ULA prefix and DHCPv6 DUID, and write them to UCI.
#
# Nothing here writes SPI NOR: bdinfo and Factory stay read-only.

: "${C2000_BDINFO_MAGIC:=KSUQK}"
: "${C2000_IDENTITY_FILE:=/etc/c2000-identity}"
: "${C2000_WIRELESS_CONFIG:=/etc/config/wireless}"

c2000_identity_log() {
	printf 'c2000-identity: %s\n' "$*" >&2
	[ -S /dev/log ] && logger -t c2000-identity "$*" 2>/dev/null
	return 0
}

c2000_identity_valid_mac() {
	local mac="$1" first

	case "$mac" in
	[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F])
		;;
	*)
		return 1
		;;
	esac

	first=${mac%%:*}
	# Unicast only: a multicast address cannot be a MAC for an interface.
	[ $((0x$first & 1)) -eq 0 ] || return 1
	[ "$mac" != '00:00:00:00:00:00' ] || return 1
	[ "$mac" != 'ff:ff:ff:ff:ff:ff' ] || return 1
	return 0
}

# Return 32 hex characters derived from the MAC.  The ULA and DUID only
# need to be stable and per-unit, not cryptographically strong.
c2000_identity_hash() {
	local value="$1" hash

	if command -v sha256sum >/dev/null 2>&1; then
		hash=$(printf '%s' "$value" | sha256sum | cut -c1-32)
		[ ${#hash} -eq 32 ] && {
			printf '%s\n' "$hash"
			return 0
		}
	fi
	if command -v md5sum >/dev/null 2>&1; then
		hash=$(printf '%s' "$value" | md5sum | cut -c1-32)
		[ ${#hash} -eq 32 ] && {
			printf '%s\n' "$hash"
			return 0
		}
	fi
	return 1
}

# Locate the bdinfo mtd by name instead of assuming mtd3, so a future
# partition layout change does not silently read the wrong partition.
c2000_identity_dev() {
	local dev _ _ name

	if [ -n "${C2000_BDINFO_DEV:-}" ]; then
		printf '%s\n' "$C2000_BDINFO_DEV"
		return 0
	fi

	[ -r /proc/mtd ] || return 1
	while read -r dev _ _ name; do
		name=${name#\"}
		name=${name%\"}
		if [ "$name" = bdinfo ]; then
			printf '/dev/%s\n' "${dev%:}"
			return 0
		fi
	done < /proc/mtd

	return 1
}

c2000_identity_bdinfo_mac() {
	local dev magic hex mac

	dev=$(c2000_identity_dev) || return 1
	[ -r "$dev" ] || return 1

	# bdinfo header: version (4, big-endian), magic "KSUQK" (5),
	# fac_mac (6 bytes).  Read the header first; fall back to the
	# "fac_mac = ..." text line for images with an unexpected header.
	magic=$(dd if="$dev" bs=1 skip=4 count=5 2>/dev/null)
	if [ "$magic" = "$C2000_BDINFO_MAGIC" ]; then
		hex=$(hexdump -v -n 6 -s 9 -e '6/1 "%02x"' "$dev" 2>/dev/null)
		if [ ${#hex} -eq 12 ]; then
			mac=$(printf '%s\n' "$hex" | sed 's/\(..\)/\1:/g; s/:$//')
			if c2000_identity_valid_mac "$mac"; then
				printf '%s\n' "$mac"
				return 0
			fi
		fi
	fi

	mac=$(dd if="$dev" bs=1024 count=64 2>/dev/null | strings |
		sed -n 's/.*fac_mac[[:space:]]*=[[:space:]]*\([0-9A-Fa-f:]\{17\}\).*/\1/p' |
		head -n 1)
	[ -n "$mac" ] || return 1
	mac=$(printf '%s\n' "$mac" | tr 'A-F' 'a-f')
	c2000_identity_valid_mac "$mac" || return 1
	printf '%s\n' "$mac"
}

c2000_identity_random_mac() {
	local hex

	hex=$(hexdump -v -n 5 -e '5/1 "%02x"' /dev/urandom 2>/dev/null)
	[ ${#hex} -eq 10 ] || return 1
	# 06: locally administered, unicast, and bit 2 set.  The 2.4G
	# derivation clears bit 2, so a base with the bit set cannot
	# collide with the LAN MAC (02 would).
	printf '%s\n' "06$hex" | sed 's/\(..\)/\1:/g; s/:$//'
}

# Primary source: bdinfo fac_mac.  If it cannot be read, reuse a MAC
# persisted on a previous run, or generate one and persist it.  The
# fallback keeps the identity stable across first-boot retries without
# touching SPI.
c2000_identity_mac() {
	local mac

	mac=$(c2000_identity_bdinfo_mac) && {
		printf '%s\n' "$mac"
		return 0
	}

	if [ -r "$C2000_IDENTITY_FILE" ]; then
		mac=$(sed -n '1{s/[[:space:]]//g;p;}' "$C2000_IDENTITY_FILE" | tr 'A-F' 'a-f')
		if c2000_identity_valid_mac "$mac"; then
			printf '%s\n' "$mac"
			return 0
		fi
	fi

	mac=$(c2000_identity_random_mac) || return 1
	if (umask 077; printf '%s\n' "$mac" > "$C2000_IDENTITY_FILE") 2>/dev/null; then
		c2000_identity_log "bdinfo unavailable; using persistent fallback MAC $mac"
	else
		c2000_identity_log "bdinfo unavailable; using ephemeral fallback MAC $mac"
	fi
	printf '%s\n' "$mac"
}

# Add one to a MAC, carrying through all six bytes.
c2000_identity_mac_add() (
	mac="$1"
	add="${2:-1}"
	IFS=:
	set -- $mac
	i=6
	carry=$add
	out=
	while [ "$i" -ge 1 ]; do
		eval "byte=\${$i}"
		byte=$((0x$byte + carry))
		carry=$((byte >> 8))
		byte=$((byte & 255))
		out=$(printf '%02x%s' "$byte" "${out:+:$out}")
		i=$((i - 1))
	done
	printf '%s\n' "$out"
)

# Vendor 2.4G MAC: clear bit 2 of the first octet.  The vendor mt_wifi
# driver does the same to keep 2.4G distinct from LAN.
c2000_identity_wifi24_mac() {
	local mac="$1" first wifi24

	c2000_identity_valid_mac "$mac" || return 1
	first=${mac%%:*}
	wifi24=$(printf '%02x:%s' "$((0x$first & 0xfb))" "${mac#*:}")
	# If fac_mac already had bit 2 clear, clearing it would give the
	# LAN MAC itself.  Fall back to +2 so the two stay distinct.
	[ "$wifi24" = "$mac" ] && wifi24=$(c2000_identity_mac_add "$mac" 2)
	printf '%s\n' "$wifi24"
}

# Vendor 5G MAC: fac_mac + 1.
c2000_identity_wifi5_mac() {
	c2000_identity_valid_mac "$1" || return 1
	c2000_identity_mac_add "$1" 1
}

# RFC 4193 /48, derived from the MAC so it survives a config reset.
c2000_identity_ula() {
	local mac="$1" hash ula

	hash=$(c2000_identity_hash "$mac") || return 1
	ula=$(printf '%s\n' "$hash" | cut -c1-10 |
		sed 's/^\(..\)\(....\)\(....\)$/fd\1:\2:\3::\/48/')
	case "$ula" in
	fd*::/48)
		printf '%s\n' "$ula"
		;;
	*)
		return 1
		;;
	esac
}

# DUID-UUID (type 4, RFC 6355), same 36-hex-character shape OpenWrt's
# default generator writes.  Deriving it from the MAC keeps it stable;
# force the RFC 4122 version (4) and variant bits so the UUID is valid.
c2000_identity_duid() {
	local mac="$1" hash prefix middle variant tail

	hash=$(c2000_identity_hash "$mac") || return 1
	[ ${#hash} -eq 32 ] || return 1

	prefix=$(printf '%s' "$hash" | cut -c1-12)
	middle=$(printf '%s' "$hash" | cut -c14-16)
	variant=$(printf '%s' "$hash" | cut -c17)
	tail=$(printf '%s' "$hash" | cut -c18-32)
	case "$variant" in
	0|1|2|3) variant=8 ;;
	4|5|6|7) variant=9 ;;
	8|9|a|b) variant=a ;;
	*) variant=b ;;
	esac

	printf '0004%s4%s%s%s\n' "$prefix" "$middle" "$variant" "$tail"
}

c2000_identity_apply_network() {
	local mac lan ula duid

	mac=$(c2000_identity_mac) || return 1
	ula=$(c2000_identity_ula "$mac") || return 1
	duid=$(c2000_identity_duid "$mac") || return 1
	lan=$mac

	uci -q get network.lan >/dev/null 2>&1 || return 1
	uci -q get network.globals >/dev/null 2>&1 || uci -q set network.globals=globals

	uci -q batch <<-EOF || return 1
		set network.lan.macaddr='$lan'
		set network.globals.ula_prefix='$ula'
		set network.globals.dhcp_default_duid='$duid'
		commit network
	EOF

	c2000_identity_log "network identity: lan=$lan ula=$ula duid=$duid"
}

c2000_identity_apply_wireless() {
	local mac w24 w5 section device band mode
	local seen24=0 seen5=0

	[ -r "$C2000_WIRELESS_CONFIG" ] || return 0

	mac=$(c2000_identity_mac) || return 1
	w24=$(c2000_identity_wifi24_mac "$mac") || return 1
	w5=$(c2000_identity_wifi5_mac "$mac") || return 1

	# Set one AP BSSID per band.  Additional APs (multi-SSID) keep the
	# mac80211-derived address, so they cannot collide with this one.
	for section in $(uci -q show wireless 2>/dev/null |
		sed -n 's/^wireless\.\([^=]*\)=wifi-iface$/\1/p'); do
		mode=$(uci -q get "wireless.$section.mode" 2>/dev/null) || continue
		[ "$mode" = ap ] || continue
		device=$(uci -q get "wireless.$section.device" 2>/dev/null) || continue
		band=$(uci -q get "wireless.$device.band" 2>/dev/null) || continue
		case "$band" in
		2g)
			[ "$seen24" = 1 ] && continue
			uci -q set "wireless.$section.macaddr=$w24" || return 1
			seen24=1
			;;
		5g)
			[ "$seen5" = 1 ] && continue
			uci -q set "wireless.$section.macaddr=$w5" || return 1
			seen5=1
			;;
		esac
	done
	uci -q commit wireless || return 1

	c2000_identity_log "wireless identity: 2.4g=$w24 5g=$w5"
}
