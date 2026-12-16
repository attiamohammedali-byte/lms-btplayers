#!/bin/sh
# Source versions used for the bundled squeezelite binaries
set -e
mkdir -p "${1:-src}" && cd "${1:-src}"
git clone --depth 1 https://github.com/ralph-irving/squeezelite
git clone --depth 1 -b v1.3.6  https://github.com/xiph/ogg
git clone --depth 1 -b v1.3.7  https://github.com/xiph/vorbis
git clone --depth 1 -b 1.4.3   https://github.com/xiph/flac
git clone --depth 1 -b 2.11.2  https://github.com/knik0/faad2
git clone --depth 1 -b 0.1.3   https://github.com/chirlu/soxr
git clone --depth 1 -b v1.30.0 https://github.com/libsdl-org/mpg123
# build needs: cmake, git, binutils (nm), ALSA headers (libasound2-dev), pip install ziglang==0.13.0
