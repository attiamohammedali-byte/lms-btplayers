#!/bin/sh
# Package the plugin and generate repo.xml
#   ./make-release.sh <base-url>
# e.g. ./make-release.sh https://github.com/you/lms-btplayers/releases/download/v1.0.0
# Upload BTPlayers-<version>.zip to <base-url>/ and publish repo.xml anywhere reachable;
# then add the repo.xml URL in LMS: Settings > Manage Plugins > Additional repositories.
set -e
cd "$(dirname "$0")"
BASE=${1:?usage: $0 <base-url-where-the-zip-will-live>}
BASE=${BASE%/}
VERSION=$(sed -n 's:.*<version>\(.*\)</version>.*:\1:p' BTPlayers/install.xml)
ZIP=BTPlayers-$VERSION.zip

mkdir -p dist
rm -f "dist/$ZIP"
chmod 755 BTPlayers/Bin/bt-helper.sh BTPlayers/Bin/*/squeezelite
# files at the zip root: LMS extracts them into Plugins/BTPlayers/
(cd BTPlayers && zip -qrX "../dist/$ZIP" . -x '*.DS_Store')
SHA=$(sha1sum "dist/$ZIP" | cut -d' ' -f1)

cat > dist/repo.xml <<EOF
<?xml version="1.0" encoding="utf-8"?>
<extensions>
	<details>
		<title lang="EN">Bluetooth Players repository</title>
	</details>
	<plugins>
		<plugin name="BTPlayers" version="$VERSION" minTarget="8.0" maxTarget="*" target="unix">
			<title lang="EN">Bluetooth Players</title>
			<desc lang="EN">Pair Bluetooth speakers and headphones from the LMS web UI and use each one as a Squeezebox player. Bundles self-contained squeezelite builds for x86_64, aarch64 and armhf (Raspberry Pi). Needs Linux with BlueZ plus BlueALSA or PulseAudio/PipeWire.</desc>
			<changes lang="EN">1.1.0: remote Bluetooth hosts - run btplayers-agent on a small board (ODROID XU4, Raspberry Pi) near the speakers and manage its players from this page. Remembers each speaker link rate.</changes>
			<category>hardware</category>
			<creator>BTPlayers contributors</creator>
			<email></email>
			<url>$BASE/$ZIP</url>
			<sha>$SHA</sha>
		</plugin>
	</plugins>
</extensions>
EOF
echo "dist/$ZIP  sha1=$SHA"
echo "dist/repo.xml -> $BASE/$ZIP"
