#!/bin/bash
# Cross-builds self-contained squeezelite binaries for the LMS Bluetooth Players plugin.
# Codecs (FLAC, Ogg Vorbis, MP3/mpg123, AAC/faad2, DSD) and the soxr resampler are linked statically.
# Only glibc (>= 2.17) and libasound.so.2 are needed at runtime, so the ALSA plugin
# system (bluealsa, pulse, pipewire) keeps working on the host.
#
# usage: build-squeezelite.sh <srcdir> <outdir> [arch...]   arch: x86_64 aarch64 armhf
set -euo pipefail
SRC=$(readlink -f "$1"); OUT=$(readlink -f "$2"); shift 2
ARCHES=${*:-"x86_64 aarch64 armhf"}
WORK=$(readlink -f "${WORK:-$PWD/work}")
ZIG="python3 -m ziglang"
# a real libasound.so.2 (any arch) supplies the symbol version of each function
REF_ASOUND=${REF_ASOUND:-$(ls /usr/lib/*/libasound.so.2 /usr/lib/libasound.so.2 2>/dev/null | head -n1 || true)}
[ -n "$REF_ASOUND" ] || { echo "need libasound.so.2 (apt install libasound2t64)"; exit 1; }
JOBS=$(nproc)

for ARCH in $ARCHES; do
  case $ARCH in
    x86_64)  T=x86_64-linux-gnu.2.17;      CPU=;                     PROC=x86_64 ;;
    aarch64) T=aarch64-linux-gnu.2.17;     CPU=;                     PROC=aarch64 ;;
    armhf)   T=arm-linux-gnueabihf.2.17;   CPU="-mcpu=arm1176jzf_s"; PROC=arm ;;   # ARMv6+VFP: runs on every Raspberry Pi
    *) echo "unknown arch $ARCH"; exit 1 ;;
  esac
  W=$WORK/$ARCH; P=$W/prefix; mkdir -p $W/bin $P
  cat > $W/bin/cc  <<EOF
#!/bin/sh
exec $ZIG cc -target $T $CPU "\$@"
EOF
  cat > $W/bin/c++ <<EOF
#!/bin/sh
exec $ZIG c++ -target $T $CPU "\$@"
EOF
  printf '#!/bin/sh\nexec %s ar "$@"\n' "$ZIG" > $W/bin/ar
  printf '#!/bin/sh\nexec %s ranlib "$@"\n' "$ZIG" > $W/bin/ranlib
  chmod +x $W/bin/*

  CM="-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=$PROC -DCMAKE_C_COMPILER=$W/bin/cc -DCMAKE_CXX_COMPILER=$W/bin/c++
      -DCMAKE_AR=$W/bin/ar -DCMAKE_RANLIB=$W/bin/ranlib -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=$P
      -DCMAKE_PREFIX_PATH=$P -DCMAKE_FIND_ROOT_PATH=$P -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON
      -DCMAKE_C_FLAGS=-O2 -DCMAKE_INSTALL_LIBDIR=lib"
  build() { local name=$1 dir=$2; shift 2
    [ -f $W/.$name ] && return
    echo "== $ARCH: $name"
    rm -rf $W/b-$name; cmake -S $dir -B $W/b-$name $CM "$@" >$W/$name.log 2>&1 || { tail -30 $W/$name.log; exit 1; }
    cmake --build $W/b-$name -j$JOBS >>$W/$name.log 2>&1 && cmake --install $W/b-$name >>$W/$name.log 2>&1 || { tail -30 $W/$name.log; exit 1; }
    touch $W/.$name; }

  build ogg    $SRC/ogg    -DINSTALL_DOCS=OFF -DBUILD_TESTING=OFF
  build vorbis $SRC/vorbis
  build flac   $SRC/flac   -DBUILD_CXXLIBS=OFF -DBUILD_PROGRAMS=OFF -DBUILD_EXAMPLES=OFF -DBUILD_TESTING=OFF -DBUILD_DOCS=OFF -DINSTALL_MANPAGES=OFF -DWITH_STACK_PROTECTOR=OFF -DWITH_FORTIFY_SOURCE=OFF
  build faad2  $SRC/faad2  -DFAAD_BUILD_CLI=OFF
  build soxr   $SRC/soxr   -DBUILD_TESTS=OFF -DBUILD_EXAMPLES=OFF -DWITH_OPENMP=OFF -DWITH_LSR_BINDINGS=OFF
  build mpg123 $SRC/mpg123/ports/cmake -DBUILD_PROGRAMS=OFF -DBUILD_LIBOUT123=OFF

  # libasound: link against a stub carrying only the soname, the real one is loaded at runtime
  echo "== $ARCH: squeezelite"
  S=$W/squeezelite; rm -rf $S; cp -r $SRC/squeezelite $S
  OPTS="-DLINKALL -DDSD -DRESAMPLE -DNO_MAD -DFLAC__NO_DLL"
  CFLAGS="-O2 -Wall -fPIC -I$P/include -I$W/alsa-inc $OPTS"
  mkdir -p $W/alsa-inc && cp -r /usr/include/alsa $W/alsa-inc/
  SRCS="main.c slimproto.c buffer.c stream.c utils.c output.c output_alsa.c output_pa.c output_stdout.c output_pack.c output_pulse.c decode.c flac.c pcm.c vorbis.c mpg.c faad.c dsd.c dop.c dsd2pcm/dsd2pcm.c process.c resample.c"
  OBJS=""
  for f in $SRCS; do o=$S/$(basename ${f%.c}).o; $W/bin/cc $CFLAGS -c $S/$f -o $o; OBJS="$OBJS $o"; done
  # stub libasound with every snd_* symbol squeezelite references, carrying the
  # same symbol versions as the real library: without them the loader binds to
  # the old ALSA_0.9 ABI of the hw_params get/set_near functions.
  nm -u $OBJS 2>/dev/null | awk '/ U snd_/{print $2}' | sort -u > $W/asound-syms.txt
  python3 -I "$(dirname "$(readlink -f "$0")")/gen-asound-stub.py" "$REF_ASOUND" $W/asound-syms.txt $W/asound-stub.c $W/asound.map
  $W/bin/cc -shared -fPIC -Wl,-soname,libasound.so.2 -Wl,--version-script=$W/asound.map -o $W/libasound.so $W/asound-stub.c
  $W/bin/cc -s -o $W/squeezelite.bin $OBJS -L$W -L$P/lib \
     -lFLAC -lvorbisfile -lvorbis -logg -lfaad -lmpg123 -lsoxr -lasound -lpthread -lm -lrt -ldl
  mkdir -p $OUT/$ARCH
  cp $W/squeezelite.bin $OUT/$ARCH/squeezelite
  file $OUT/$ARCH/squeezelite
done
