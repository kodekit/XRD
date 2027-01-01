#!/usr/bin/env bash
# Builds the pinned FreeRDP as static libraries into deps/<os>-<arch>.
# macOS needs: Xcode, cmake, ninja, pkg-config, openssl@3 (Homebrew).
# Debian/Ubuntu needs: cmake ninja-build pkg-config libssl-dev libopenh264-dev.
set -euo pipefail

FREERDP_VERSION=3.35.1
FREERDP_COMMIT=99feb58123c83346e5135378928383dd556ade0b

root="$(cd "$(dirname "$0")/.." && pwd)"
os="$(uname -s | tr '[:upper:]' '[:lower:]')"
prefix="${XRD_DEPS:-$root/deps}/$os-$(uname -m)"
stamp="$prefix/.freerdp-$FREERDP_COMMIT-$(cksum < "$0" | cut -d' ' -f1)"
[ -f "$stamp" ] && { echo "FreeRDP $FREERDP_VERSION already built in $prefix"; exit 0; }

work="${XRD_BUILD_TMP:-$root/.build/freerdp}"
src="${FREERDP_SRC:-$work/src}"
if [ ! -d "$src" ]; then
  git clone --quiet --depth 1 --branch "$FREERDP_VERSION" https://github.com/FreeRDP/FreeRDP "$src"
fi
# The tag must still point at the commit this script was reviewed with.
actual="$(git -c safe.directory='*' -C "$src" rev-parse HEAD)"
[ "$actual" = "$FREERDP_COMMIT" ] || { echo "FreeRDP commit mismatch: $actual" >&2; exit 1; }

args=(
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib
  -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF -DBUILD_SHARED_LIBS=OFF -DBUILTIN_CHANNELS=ON
  -DWITH_CLIENT_COMMON=ON -DWITH_CLIENT=OFF -DWITH_CLIENT_SDL=OFF -DWITH_SERVER=OFF
  -DWITH_SAMPLE=OFF -DWITH_MANPAGES=OFF -DWITH_X11=OFF -DWITH_WAYLAND=OFF
  -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_CAIRO=OFF -DWITH_CUPS=OFF -DWITH_FUSE=OFF
  -DWITH_PCSC=OFF -DWITH_PKCS11=OFF -DWITH_KRB5=OFF -DWITH_AAD=OFF -DWITH_JSON_DISABLED=ON
  -DWITH_WEBVIEW=OFF -DWITH_OPUS=OFF -DWITH_CCACHE=OFF -DWITH_CLANG_FORMAT=OFF
  # The Windows sign-in (NTLM) needs MD4 and RC4. OpenSSL 3 keeps them in a separate file that other Macs do not have.
  -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_RC4=ON
  -DWITH_VERBOSE_WINPR_ASSERT=OFF -DWITH_UNICODE_BUILTIN=OFF
  -DCHANNEL_URBDRC=OFF -DCHANNEL_SMARTCARD=OFF -DCHANNEL_PRINTER=OFF -DCHANNEL_TSMF=OFF
  -DCHANNEL_RDPECAM=OFF -DCHANNEL_AUDIN=OFF -DCHANNEL_SSHAGENT=OFF -DCHANNEL_RAIL=OFF
  -DCHANNEL_REMDESK=OFF -DCHANNEL_ENCOMSP=OFF
)
if [ "$os" = darwin ]; then
  args+=( -DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-26.0}"
          -DOPENSSL_ROOT_DIR="$(brew --prefix openssl@3)" -DOPENSSL_USE_STATIC_LIBS=ON
          -DWITH_APPLE_VIDEOTOOLBOX=ON )
else
  args+=( -DWITH_OPENH264=ON -DWITH_ALSA=OFF -DWITH_PULSE=OFF -DWITH_OSS=OFF
          -DCMAKE_POSITION_INDEPENDENT_CODE=ON )
fi
mkdir -p "$work"
cmake -G Ninja -S "$src" -B "$work/build-$os" "${args[@]}"
cmake --build "$work/build-$os" --target install
if [ "$os" = darwin ]; then
  # Linked statically, so the app does not depend on Homebrew.
  mkdir -p "$prefix/lib"
  cp "$(brew --prefix openssl@3)"/lib/lib{ssl,crypto}.a "$prefix/lib/"
fi
mkdir -p "$prefix" && touch "$stamp"
echo "FreeRDP $FREERDP_VERSION installed in $prefix"
