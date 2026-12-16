#!/bin/sh
# Bluetooth helper for the LMS "Bluetooth Players" plugin.
# Wraps bluetoothctl (BlueZ 5) so the plugin never blocks on it.
#
#   bt-helper.sh status                 list controller, diagnostics and known devices
#   bt-helper.sh scan <seconds>         discover devices, then print them
#   bt-helper.sh pair <MAC>             scan, pair, trust and connect a device
#   bt-helper.sh connect|disconnect|remove <MAC>
#   bt-helper.sh power on|off
#   bt-helper.sh pulse-run <MAC> -- <command...>   run command with PULSE_SINK set to the device's sink

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH
export LC_ALL=C

BTCTL=$(command -v bluetoothctl)
TIMEOUT=$(command -v timeout)

die() { echo "ERROR|$*"; exit 1; }

valid_mac() {
	echo "$1" | grep -Eq '^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$' || die "invalid address '$1'"
}

# run a single bluetoothctl command with a time limit
btc() {
	if [ -n "$TIMEOUT" ]; then "$TIMEOUT" 8 "$BTCTL" "$@" 2>&1; else "$BTCTL" "$@" 2>&1; fi
}

# feed a scripted interactive session to bluetoothctl; "sleep N" entries pause the script.
# Works with every BlueZ 5 version (no reliance on --timeout or --agent options).
session() {
	{
		for c in "$@"; do
			case "$c" in
				sleep\ *) sleep "${c#sleep }" ;;
				*) echo "$c"; sleep 0.3 ;;
			esac
		done
		sleep 1
		echo quit
	} | "$BTCTL" 2>&1 | sed -e 's/\x1b\[[0-9;]*[a-zA-Z]//g' -e 's/\r//g' -e 's/\x01\|\x02//g' | grep -v '^\s*$'
}

info_line() {
	mac=$1
	info=$(btc info "$mac")
	field() { echo "$info" | sed -n "s/^[[:space:]]*$1: //p" | head -n1; }
	name=$(field Alias); [ -n "$name" ] || name=$(field Name); [ -n "$name" ] || name=$mac
	paired=$(field Paired); trusted=$(field Trusted); connected=$(field Connected); icon=$(field Icon)
	# devices offering A2DP sink (0000110b) can play audio
	if echo "$info" | grep -qi '0000110b'; then audio=yes; else audio=no; fi
	echo "DEV|$mac|${paired:-no}|${trusted:-no}|${connected:-no}|${icon:-}|$audio|$name"
}

list_devices() {
	btc devices | sed -n 's/^Device \([0-9A-Fa-f:]\{17\}\) .*/\1/p' | sort -u | while read -r mac; do
		info_line "$mac"
	done
}

SOCK=${DBUS_SYSTEM_BUS_ADDRESS#unix:path=}
[ -n "$SOCK" ] || SOCK=/run/dbus/system_bus_socket

# is a D-Bus name owned on the system bus? 0 yes, 1 no, 2 can't tell
has_name() {
	command -v dbus-send >/dev/null 2>&1 || return 2
	[ -S "$SOCK" ] || return 2
	r=$(dbus-send --system --print-reply --dest=org.freedesktop.DBus /org/freedesktop/DBus \
		org.freedesktop.DBus.NameHasOwner "string:$1" 2>/dev/null) || return 2
	echo "$r" | grep -q 'boolean true'
}

# service state: local process, or (in a container) a name on the host's system bus
svc() {
	label=$1 proc=$2 name=$3
	if pgrep -x "$proc" >/dev/null 2>&1; then echo "DIAG|$label|running"; return; fi
	has_name "$name"; rc=$?
	if [ $rc -eq 0 ]; then echo "DIAG|$label|running (found on D-Bus)";
	elif [ ! -S "$SOCK" ]; then echo "DIAG|$label|no D-Bus socket at $SOCK (in Docker: mount /run/dbus)";
	elif [ $rc -eq 1 ]; then echo "DIAG|$label|not running";
	else echo "DIAG|$label|unknown (install dbus-bin to check)"; fi
}

diag() {
	echo "DIAG|user|$(id -un 2>/dev/null) uid=$(id -u) ($(id -Gn 2>/dev/null))"
	if [ -f /.dockerenv ] || grep -qa 'docker\|containerd\|kubepods' /proc/1/cgroup 2>/dev/null; then echo "DIAG|container|yes"; fi
	echo "DIAG|bluetoothctl|${BTCTL:-missing (install bluez)}"
	if [ -n "$BTCTL" ]; then echo "DIAG|bluez|$("$BTCTL" --version 2>/dev/null | head -n1)"; fi
	svc bluetoothd bluetoothd org.bluez
	svc bluealsa bluealsa org.bluealsa
	plug=""
	for f in /usr/lib/*/alsa-lib/libasound_module_pcm_bluealsa.so /usr/lib/alsa-lib/libasound_module_pcm_bluealsa.so; do
		[ -e "$f" ] && plug=$f
	done
	if [ -n "$plug" ]; then
		echo "DIAG|bluealsa ALSA plugin|installed"
	else
		echo "DIAG|bluealsa ALSA plugin|missing (install libasound2-plugin-bluez bluez-alsa-utils)"
	fi
	if pgrep -x pipewire >/dev/null 2>&1; then echo "DIAG|pipewire|running"; fi
	if pgrep -x pulseaudio >/dev/null 2>&1; then echo "DIAG|pulseaudio|running"; fi
}

cmd=$1; shift 2>/dev/null

case "$cmd" in
	status)
		diag
		[ -n "$BTCTL" ] || { echo "CTRL|none"; exit 0; }
		show=$(btc show)
		if echo "$show" | grep -q '^Controller'; then
			powered=$(echo "$show" | sed -n 's/^[[:space:]]*Powered: //p' | head -n1)
			echo "CTRL|$(echo "$show" | sed -n 's/^Controller \([0-9A-Fa-f:]*\).*/\1/p' | head -n1)|${powered:-unknown}"
		else
			echo "CTRL|none|$(echo "$show" | head -n1)"
		fi
		list_devices
		;;
	scan)
		[ -n "$BTCTL" ] || die "bluetoothctl not found - install the bluez package"
		secs=${1:-15}
		echo "Scanning for $secs seconds..."
		session "power on" "scan on" "sleep $secs" "scan off" | grep -E 'NEW|CHG.*Name|Discovery|Failed|not available|rror' | head -n 60
		list_devices
		;;
	pair)
		[ -n "$BTCTL" ] || die "bluetoothctl not found - install the bluez package"
		valid_mac "$1"
		echo "Pairing $1 (make sure the device is in pairing mode)..."
		session "power on" "agent NoInputNoOutput" "default-agent" "scan on" "sleep 8" \
			"pair $1" "sleep 12" "trust $1" "scan off" "connect $1" "sleep 6"
		info_line "$1"
		;;
	connect)
		[ -n "$BTCTL" ] || die "bluetoothctl not found"
		valid_mac "$1"
		btc connect "$1"
		sleep 2
		info_line "$1"
		;;
	disconnect)
		[ -n "$BTCTL" ] || die "bluetoothctl not found"
		valid_mac "$1"
		btc disconnect "$1"
		info_line "$1"
		;;
	remove)
		[ -n "$BTCTL" ] || die "bluetoothctl not found"
		valid_mac "$1"
		btc remove "$1"
		;;
	power)
		[ -n "$BTCTL" ] || die "bluetoothctl not found"
		btc power "${1:-on}"
		;;
	pulse-run)
		valid_mac "$1"
		mac=$1; shift
		[ "$1" = "--" ] && shift
		under=$(echo "$mac" | tr ':' '_')
		sink=""
		if command -v pactl >/dev/null 2>&1; then
			sink=$(pactl list short sinks 2>/dev/null | awk '{print $2}' | grep -i "$under" | head -n1)
		fi
		# PipeWire naming if the sink is not present (yet)
		[ -n "$sink" ] || sink="bluez_output.$under.1"
		export PULSE_SINK="$sink"
		exec "$@"
		;;
	*)
		echo "usage: $0 status|scan <secs>|pair|connect|disconnect|remove <MAC>|power on|off|pulse-run <MAC> -- cmd"
		exit 2
		;;
esac
