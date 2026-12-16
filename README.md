# Bluetooth Players for Lyrion Music Server

This LMS plugin pairs Bluetooth speakers and headphones from the LMS web UI. Each device you enable gets its own bundled **squeezelite** instance, so it shows up as an ordinary Squeezebox player.

* Self-contained squeezelite 2.0.0-1613 for **x86_64, aarch64 and armhf** (ARMv6+VFP, so it runs on every Raspberry Pi). The FLAC, Ogg Vorbis, MP3 (mpg123), AAC (faad2) and DSD decoders and the soxr resampler are linked in statically. At runtime it only needs glibc ≥ 2.17 and `libasound.so.2`.
* You can scan, pair (which also trusts and connects), connect, disconnect and forget devices on the plugin's settings page.
* Players can stay listed while a speaker is off. Pressing **play** connects the speaker automatically.
* Optional: disconnect a speaker when its player is powered off, and retry connections periodically.
* Audio goes out through **BlueALSA** (recommended for headless servers), **PulseAudio/PipeWire**, or any custom ALSA device (`%MAC%` placeholder).

## Host setup (once)

Debian, Ubuntu and Raspberry Pi OS:

```sh
sudo apt install bluez bluez-alsa-utils        # bluez-alsa-utils provides the bluealsa daemon
sudo systemctl enable --now bluetooth bluealsa
sudo usermod -aG bluetooth,audio squeezeboxserver   # the user LMS runs as
sudo systemctl restart lyrionmusicserver            # or logitechmediaserver on older installs
```

On Raspberry Pi OS Bookworm with PipeWire, either choose the PulseAudio/PipeWire backend and run LMS as your desktop user, or switch to BlueALSA.

## Remote Bluetooth hosts (ODROID XU4, Raspberry Pi, …)

Bluetooth only reaches about 10 m, so speakers often live in rooms away from the server. Put a small Linux board with a Bluetooth adapter near them and run **btplayers-agent** on it. Its speakers become LMS players too, and you manage them from the same plugin page. You can add as many hosts as you like.

```
LMS (any machine, Docker is fine) ── HTTP :9876 ──▶ XU4: btplayers-agent ─▶ bluetoothctl / BlueALSA
        ▲                                                │
        └──────────── slimproto :3483 ◀──── squeezelite (one per speaker)
```

1. On the board, flash a **minimal** (no desktop) Debian-based image. For the XU4, use Armbian Minimal (Debian 13). Plug the USB Bluetooth dongle into the **USB 2.0 port**, because USB 3.0 interferes with 2.4 GHz.
2. Install the agent:
   ```sh
   curl -fsSL https://raw.githubusercontent.com/attiamohammedali-byte/lms-btplayers/main/agent/install-agent.sh | sudo sh
   ```
   This installs bluez, BlueALSA and the right squeezelite build (armhf on the XU4), creates a `btplayers` service, and prints an **address and token**.
3. In LMS, go to *Settings → Advanced → Bluetooth Players → Remote hosts*. Enter the address and token, give it a name, and click *Apply*. A new section for that host appears. Use **Scan** and then **Pair** there.
4. If LMS only uses remote hosts, untick *Use this server's Bluetooth*. On Docker you then don't need the D-Bus mount, the AppArmor option or `custom-init.sh` at all.

Notes:
* The agent keeps its players running when LMS restarts. Removing a device, or the whole host, stops them.
* Remote players connect to LMS on port 3483. The plugin uses the address the agent sees LMS connecting from. If that's wrong (VPN, unusual NAT), set *LMS address remote players connect to*.
* Agent logs: `journalctl -u btplayers-agent -f`. Player logs: `/var/log/btplayers/`.
* The agent only accepts the plugin's Bluetooth actions, and only when the request carries the token. Keep port 9876 on your LAN.

## Docker (lmscommunity/lyrionmusicserver)

BlueZ and BlueALSA run on the **host**. The container reaches them through the host's system D-Bus, and the bundled squeezelite plays through the BlueALSA ALSA plugin. No `/dev/snd` and no privileged mode are needed.

1. On the host:
   ```sh
   sudo apt install bluez bluez-alsa-utils
   sudo systemctl enable --now bluetooth bluealsa
   getent group bluetooth | cut -d: -f3     # -> BT_GID
   getent group audio | cut -d: -f3         # -> AUDIO_GID (usually 29)
   ```
2. Copy [`docker/custom-init.sh`](docker/custom-init.sh) into the folder you mount as `/config`. The image runs it as root at every start. It installs `bluetoothctl`, the BlueALSA ALSA plugin and `dbus-send` inside the container. It also gives the LMS user the host's bluetooth and audio group IDs, which is what the host's D-Bus checks.
3. Add to your container ([full example](docker/docker-compose.yml)):
   ```yaml
       volumes:
         - /run/dbus:/run/dbus:ro
       environment:
         - BT_GID=<host bluetooth gid>
         - AUDIO_GID=29
       security_opt:
         - apparmor:unconfined      # SELinux hosts: label:disable
   ```
   The `security_opt` matters because Docker's default AppArmor profile blocks D-Bus. Without it, the handshake fails with "Sender is not authorized to send message" or "An AppArmor policy prevents this sender…".

   `group_add:` does **not** work for this, because the image's start script resets the groups. Use the env vars.
4. Recreate the container, then install the plugin from the repository as below.

If you'd rather change the host than the container, [`docker/lms-btplayers-dbus.conf`](docker/lms-btplayers-dbus.conf) grants the container's UID access instead. Instructions are inside the file.

The plugin's settings page shows `container: yes` and checks bluetoothd and bluealsa over D-Bus, so you can see straight away whether the mount and groups are right.

## Install from the repository

1. Repository URL: `https://raw.githubusercontent.com/attiamohammedali-byte/lms-btplayers/main/repo.xml`
1. In LMS go to *Settings → Manage Plugins*, paste the `repo.xml` URL into **Additional repositories**, and click *Apply*.
2. Tick **Bluetooth Players**, click *Apply*, then restart LMS.
3. Go to *Settings → Advanced → Bluetooth Players*. Put the speaker in pairing mode, then click **Scan** and then **Pair**.

## Publishing your own repo

```sh
./make-release.sh https://raw.githubusercontent.com/attiamohammedali-byte/lms-btplayers/main/dist
# upload dist/BTPlayers-1.0.0.zip to that release, and publish dist/repo.xml
# (e.g. commit it and use its raw.githubusercontent.com URL)
```

`repo.xml` carries the zip's SHA1. LMS refuses the download if the SHA1 doesn't match, so rerun the script whenever you rebuild the zip.

## Rebuilding squeezelite

```sh
pip install ziglang==0.13.0      # zig is used as the cross compiler
build/fetch-sources.sh src
build/build-squeezelite.sh src BTPlayers/Bin x86_64 aarch64 armhf
```

## Troubleshooting

* **The speaker is connected but plays no audio, and the time counter loops back to 0:** PipeWire or PulseAudio on the host has taken the speaker, so BlueALSA can't use it (`pactl info` shows whether one is running). On the host, disable WirePlumber's Bluetooth handling:
  ```sh
  mkdir -p ~/.config/wireplumber/wireplumber.conf.d
  printf 'wireplumber.profiles = {\n  main = {\n    monitor.bluez = disabled\n  }\n}\n' > ~/.config/wireplumber/wireplumber.conf.d/80-no-bluetooth.conf
  systemctl --user restart wireplumber
  ```
  Then disconnect and reconnect the speaker. `bluealsa-aplay -L` should now list it.

* The settings page shows what the plugin detected: the controller, bluetoothd, BlueALSA, the LMS user's groups, and the squeezelite binary it picked.
* Each player logs to `btplayer-<mac>.log` in the LMS log folder. Set `-d` to `output=info` for more detail.
* If audio stutters, raise the ALSA buffer (e.g. `300:4::0`). BlueALSA needs `mmap` 0, which is the last field.
* If pairing fails, the device must be in pairing mode during the ~20 s pair sequence. The output of the last action is shown on the page.

Licence: squeezelite is GPLv3 (Adrian Smith, Ralph Irving). The binaries were built from https://github.com/ralph-irving/squeezelite.
