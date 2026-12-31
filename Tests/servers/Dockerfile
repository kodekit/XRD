# Test servers only: xrdp plus two VNC servers on one throwaway box.
ARG BASE=ubuntu:26.04
FROM $BASE
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
  xrdp xorgxrdp tigervnc-standalone-server tigervnc-tools x11vnc xvfb openbox xterm xclip x11-utils x11-xserver-utils \
  xdotool dbus-x11 openssl ca-certificates procps >/dev/null
COPY start.sh /start.sh
COPY session.sh /etc/xrdp/startwm.sh
RUN chmod +x /start.sh /etc/xrdp/startwm.sh && useradd -m -s /bin/bash xrd && echo 'xrd:xrd-test-1' | chpasswd
CMD ["/start.sh"]
