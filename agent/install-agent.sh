#!/bin/sh
# Installs btplayers-agent: turns this Linux box (ODROID XU4, Raspberry Pi, any
# Debian/Ubuntu/Armbian/DietPi machine with a Bluetooth adapter) into a remote
# Bluetooth player host for the LMS "Bluetooth Players" plugin.
#
#   curl -fsSL https://raw.githubusercontent.com/attiamohammedali-byte/lms-btplayers/main/agent/install-agent.sh | sudo sh
#
# Re-running updates the agent and squeezelite but keeps the token.
# Options (environment): PORT=9876  REPO=<raw base URL>  BRANCH=main
set -eu

REPO=${REPO:-https://raw.githubusercontent.com/attiamohammedali-byte/lms-btplayers}
BRANCH=${BRANCH:-main}
PORT=${PORT:-9876}
DIR=/opt/btplayers
CONF=/etc/btplayers-agent.json
USER_NAME=btplayers

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run as root (sudo)"
command -v apt-get >/dev/null || die "needs a Debian-based system (apt-get)"

case "$(dpkg --print-architecture)" in
	armhf|armel) ARCH=armhf ;;
	arm64)       ARCH=aarch64 ;;
	amd64)       ARCH=x86_64 ;;
	*) die "unsupported architecture $(dpkg --print-architecture)" ;;
esac

say "Installing packages (bluez, bluez-alsa, python3)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends bluez bluez-alsa-utils libasound2-plugin-bluez \
	python3 dbus-bin curl ca-certificates >/dev/null 2>&1 || \
apt-get install -y -qq --no-install-recommends bluez bluez-alsa-utils libasound2-plugin-bluez \
	python3 curl ca-certificates >/dev/null
# firmware for common Realtek USB dongles (RTL8761B etc.), if the distro has it
apt-get install -y -qq --no-install-recommends firmware-realtek >/dev/null 2>&1 || true

say "Downloading agent and squeezelite ($ARCH)"
mkdir -p "$DIR"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fetch() { curl -fsSL "$REPO/$BRANCH/$1" -o "$TMP/$2" || die "download failed: $1"; }
fetch agent/btplayers-agent.py        btplayers-agent.py
fetch BTPlayers/Bin/bt-helper.sh      bt-helper.sh
fetch "BTPlayers/Bin/$ARCH/squeezelite" squeezelite
chmod 755 "$TMP"/*
"$TMP/squeezelite" -? 2>&1 | grep -q Squeezelite || die "the downloaded squeezelite does not run on this machine"
systemctl stop btplayers-agent 2>/dev/null || true
install -m 755 "$TMP/btplayers-agent.py" "$TMP/bt-helper.sh" "$TMP/squeezelite" "$DIR/"

say "Creating service user $USER_NAME"
getent group bluetooth >/dev/null || groupadd -r bluetooth
id "$USER_NAME" >/dev/null 2>&1 || useradd -r -M -d /var/lib/btplayers -s /usr/sbin/nologin "$USER_NAME"
usermod -aG bluetooth,audio "$USER_NAME"
mkdir -p /var/lib/btplayers /var/log/btplayers
chown "$USER_NAME": /var/lib/btplayers /var/log/btplayers

# BlueZ only lets the bluetooth group talk to it if the distro policy says so: make sure
if ! grep -qs 'group="bluetooth"' /etc/dbus-1/system.d/bluetooth.conf /usr/share/dbus-1/system.d/bluetooth.conf; then
	cat > /etc/dbus-1/system.d/btplayers-bluetooth.conf <<'EOF'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <policy group="bluetooth">
    <allow send_destination="org.bluez"/>
  </policy>
</busconfig>
EOF
	systemctl reload dbus 2>/dev/null || true
fi

if [ -f "$CONF" ]; then
	say "Keeping existing token in $CONF"
else
	TOKEN=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')
	printf '{"port": %s, "bind": "0.0.0.0", "token": "%s"}\n' "$PORT" "$TOKEN" > "$CONF"
fi
chown root:"$USER_NAME" "$CONF"
chmod 640 "$CONF"

say "Enabling Bluetooth and BlueALSA"
# power the adapter on at boot
if [ -f /etc/bluetooth/main.conf ]; then
	sed -i 's/^#\?\s*AutoEnable\s*=.*/AutoEnable=true/' /etc/bluetooth/main.conf
	grep -q '^AutoEnable' /etc/bluetooth/main.conf || printf '\n[Policy]\nAutoEnable=true\n' >> /etc/bluetooth/main.conf
fi
systemctl enable --now bluetooth >/dev/null 2>&1 || true
BA=$(systemctl list-unit-files 'bluealsa*.service' --no-legend 2>/dev/null | awk '{print $1}' | grep -E '^bluealsad?\.service$' | head -n1)
[ -n "$BA" ] && systemctl enable --now "$BA" >/dev/null 2>&1 || true
# a desktop sound server would grab the speakers before BlueALSA can
if pgrep -x pipewire >/dev/null || pgrep -x pulseaudio >/dev/null; then
	echo "WARNING: PipeWire/PulseAudio is running and will take Bluetooth speakers away from BlueALSA."
	echo "         Disable its Bluetooth module (see the README) or use a minimal image without a desktop."
fi

say "Installing systemd service"
cat > /etc/systemd/system/btplayers-agent.service <<EOF
[Unit]
Description=Bluetooth Players agent for Lyrion Music Server
After=network-online.target bluetooth.service ${BA:-bluealsa.service}
Wants=network-online.target bluetooth.service

[Service]
User=$USER_NAME
Group=$USER_NAME
SupplementaryGroups=bluetooth audio
ExecStart=/usr/bin/python3 $DIR/btplayers-agent.py
Restart=always
RestartSec=3
Nice=-5
LimitMEMLOCK=infinity

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now btplayers-agent >/dev/null
sleep 2
systemctl is-active --quiet btplayers-agent || { journalctl -u btplayers-agent -n 20 --no-pager; die "agent did not start"; }

TOKEN=$(python3 -c "import json; print(json.load(open('$CONF'))['token'])")
IP=$(hostname -I 2>/dev/null | awk '{print $1}')
echo
say "Done. In LMS: Settings > Advanced > Bluetooth Players > Remote hosts, add:"
echo "    Address: ${IP:-$(hostname)}:$PORT"
echo "    Token:   $TOKEN"
echo
echo "Then use Scan / Pair in that host's section. Agent log: journalctl -u btplayers-agent -f"
