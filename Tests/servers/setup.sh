#!/bin/sh
# Turns a fresh Debian 13 or Ubuntu into the test computer. DESKTOP=xfce4 adds a desktop for xrdp.
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  xrdp xorgxrdp tigervnc-standalone-server tigervnc-tools x11vnc xvfb openbox xterm xclip x11-utils x11-xserver-utils \
  xdotool fuse3 dbus-x11 openssl ca-certificates procps curl $DESKTOP >/dev/null
id xrd >/dev/null 2>&1 || useradd -m -s /bin/bash xrd
echo 'xrd:xrd-test-1' | chpasswd
cd "$(dirname "$0")"
install -m 755 session.sh /etc/xrdp/startwm.sh
install -m 755 start.sh /start.sh
if [ -f shadow-h264 ]; then
  apt-get install -y -qq --no-install-recommends 'libopenh264-[0-9]*' libxinerama1 libxdamage1 libxfixes3 libxtst6 libicu76 >/dev/null
  install -m 755 shadow-h264 /shadow-h264
fi
