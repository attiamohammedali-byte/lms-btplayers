#!/bin/sh
# Lyrion Music Server container: Bluetooth Players support.
# Copy to /config/custom-init.sh (the folder you mount as /config). The
# lmscommunity/lyrionmusicserver image runs it as root before LMS starts.
#
# Environment (set in docker-compose / docker run):
#   BT_GID     gid of the HOST's "bluetooth" group   (getent group bluetooth | cut -d: -f3)
#   AUDIO_GID  gid of the HOST's "audio" group       (default 29 on Debian/Ubuntu/Raspberry Pi OS)
#
# The host's D-Bus decides access by the caller's real group ids, so the LMS
# user inside the container gets groups with the host's ids.

set -u
PKGS="bluez bluez-alsa-utils libasound2-plugin-bluez dbus-bin"

need=""
command -v bluetoothctl >/dev/null 2>&1 || need=1
command -v dbus-send    >/dev/null 2>&1 || need=1
ls /usr/lib/*/alsa-lib/libasound_module_pcm_bluealsa.so >/dev/null 2>&1 || need=1

if [ -n "$need" ]; then
	echo "[btplayers] installing $PKGS"
	export DEBIAN_FRONTEND=noninteractive
	apt-get update -qq && apt-get install -y -qq --no-install-recommends $PKGS >/dev/null \
		|| echo "[btplayers] package install failed"
	rm -rf /var/lib/apt/lists/*
fi

# the daemons run on the host, never inside the container
pkill -x bluetoothd 2>/dev/null
pkill -x bluealsa  2>/dev/null

join_gid() {   # join_gid <gid> <preferred name>
	gid=$1; want=$2
	[ -n "$gid" ] || return 0
	name=$(getent group "$gid" | cut -d: -f1)
	if [ -z "$name" ]; then
		if getent group "$want" >/dev/null; then name="host-$want"; else name=$want; fi
		groupadd -g "$gid" "$name" || return 1
	fi
	usermod -aG "$name" squeezeboxserver && echo "[btplayers] squeezeboxserver joined $name (gid $gid)"
}

join_gid "${AUDIO_GID:-29}" audio
if [ -n "${BT_GID:-}" ]; then
	join_gid "$BT_GID" bluetooth
else
	echo "[btplayers] BT_GID not set - pairing needs it unless the host D-Bus policy allows everyone"
fi

[ -S /run/dbus/system_bus_socket ] || echo "[btplayers] /run/dbus/system_bus_socket missing - mount the host's /run/dbus"
exit 0
