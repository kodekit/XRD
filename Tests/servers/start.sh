#!/bin/bash
# 3389 xrdp | 3391 FreeRDP shadow server with H.264, if it was built | 3392 the same with the Windows sign-in (NLA) | 5901 TigerVNC VncAuth | 5902 TigerVNC TLSVnc+X509Vnc | 5903 x11vnc | 5904 TigerVNC without a password
sed -i 's/^#\?FuseMountName=.*/FuseMountName=thinclient_drives/' /etc/xrdp/sesman.ini
[ -e /dev/fuse ] && chmod 666 /dev/fuse   # for the shared folder of xrdp
mkdir -p /run/dbus; [ -S /run/dbus/system_bus_socket ] || dbus-daemon --system --fork
[ -e /run/xrdp/xrdp.pid ] || { /usr/sbin/xrdp-sesman && /usr/sbin/xrdp; }
su xrd -c '
  mkdir -p ~/.vnc && cd ~ && printf "secret12\nsecret12\nn\n" | tigervncpasswd ~/.vnc/passwd >/dev/null 2>&1
  openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=xrd-test -days 30 -keyout ~/.vnc/key.pem -out ~/.vnc/cert.pem 2>/dev/null
  common="-geometry 1280x800 -depth 24 -localhost=0 -AcceptSetDesktopSize=1"
  Xtigervnc :1 $common -rfbport 5901 -SecurityTypes VncAuth -PasswordFile ~/.vnc/passwd &
  Xtigervnc :2 $common -rfbport 5902 -SecurityTypes TLSVnc,X509Vnc -PasswordFile ~/.vnc/passwd -X509Cert ~/.vnc/cert.pem -X509Key ~/.vnc/key.pem &
  Xtigervnc :4 $common -rfbport 5904 -SecurityTypes None &
  Xvfb :3 -screen 0 1024x768x24 &
  Xvfb :5 -screen 0 1280x800x24 &
  sleep 2
  for d in 1 2 3 4 5; do DISPLAY=:$d /etc/xrdp/startwm.sh & done
  sleep 1
  x11vnc -display :3 -rfbport 5903 -rfbauth ~/.vnc/passwd -forever -shared -bg -o /tmp/x11vnc.log
  for d in 1 2 4; do DISPLAY=:$d tigervncconfig -nowin & done
  [ -x /shadow-h264 ] && DISPLAY=:5 /shadow-h264 /port:3391 -auth /sec:tls >/tmp/shadow.log 2>&1 &
  # Like Windows: NLA with an NTLM hash of the password xrd-test-1
  echo 'xrd:::53a2ad1a7166ca3e4961f40e478bd91f:::' > /tmp/sam
  [ -x /shadow-h264 ] && DISPLAY=:5 /shadow-h264 /port:3392 /sam-file:/tmp/sam /sec:nla >/tmp/shadow-nla.log 2>&1 &
  wait' &
wait
