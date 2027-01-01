#!/usr/bin/env bash
# Builds FreeRDP's own server with an H.264 encoder. Tests only: distributions ship it without H.264.
# usage: build-test-shadow.sh FREERDP_SOURCE OUTPUT_FILE   (Debian/Ubuntu)
set -euo pipefail
build="$(mktemp -d)"
off=(CLIENT CLIENT_COMMON CLIENT_CHANNELS PROXY WAYLAND FFMPEG SWSCALE CUPS FUSE PCSC PKCS11 KRB5 AAD WINPR_JSON
     ALSA PULSE OSS MANPAGES SAMPLE CCACHE)
args=(); for o in "${off[@]}"; do args+=("-DWITH_$o=OFF"); done
cmake -G Ninja -S "$1" -B "$build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF -DBUILD_SHARED_LIBS=OFF -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_RC4=ON \
  -DWITH_SERVER=ON -DWITH_SHADOW=ON -DWITH_X11=ON -DWITH_OPENH264=ON -DCHANNEL_URBDRC=OFF "${args[@]}"
cmake --build "$build" --target freerdp-shadow-cli
cp "$(find "$build" -type f -perm -u+x -name 'freerdp-shadow-cli*' | head -1)" "$2"
rm -rf "$build"
