#!/bin/bash
# 3389 xrdp | 5901 TigerVNC VncAuth | 5902 TigerVNC TLSVnc+X509Vnc | 5903 x11vnc | 5904 TigerVNC without a password
sed -i 's/^#\?FuseMountName=.*/FuseMountName=thinclient_drives/' /etc/xrdp/sesman.ini
mkdir -p /run/dbus && dbus-daemon --system --fork
/usr/sbin/xrdp-sesman && /usr/sbin/xrdp
su xrd -c '
  mkdir -p ~/.vnc && cd ~ && printf "secret12\nsecret12\nn\n" | tigervncpasswd ~/.vnc/passwd >/dev/null 2>&1
  openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=xrd-test -days 30 -keyout ~/.vnc/key.pem -out ~/.vnc/cert.pem 2>/dev/null
  common="-geometry 1280x800 -depth 24 -localhost=0 -AcceptSetDesktopSize=1"
  Xtigervnc :1 $common -rfbport 5901 -SecurityTypes VncAuth -PasswordFile ~/.vnc/passwd &
  Xtigervnc :2 $common -rfbport 5902 -SecurityTypes TLSVnc,X509Vnc -PasswordFile ~/.vnc/passwd -X509Cert ~/.vnc/cert.pem -X509Key ~/.vnc/key.pem &
  Xtigervnc :4 $common -rfbport 5904 -SecurityTypes None &
  Xvfb :3 -screen 0 1024x768x24 &
  sleep 2
  for d in 1 2 3 4; do DISPLAY=:$d /etc/xrdp/startwm.sh & done
  sleep 1
  x11vnc -display :3 -rfbport 5903 -rfbauth ~/.vnc/passwd -forever -shared -bg -o /tmp/x11vnc.log
  for d in 1 2 4; do DISPLAY=:$d tigervncconfig -nowin & done
  wait' &
wait
