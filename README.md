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

* The settings page shows what the plugin detected: the controller, bluetoothd, BlueALSA, the LMS user's groups, and the squeezelite binary it picked.
* Each player logs to `btplayer-<mac>.log` in the LMS log folder. Set `-d` to `output=info` for more detail.
* If audio stutters, raise the ALSA buffer (e.g. `300:4::0`). BlueALSA needs `mmap` 0, which is the last field.
* If pairing fails, the device must be in pairing mode during the ~20 s pair sequence. The output of the last action is shown on the page.

Licence: squeezelite is GPLv3 (Adrian Smith, Ralph Irving). The binaries were built from https://github.com/ralph-irving/squeezelite.
