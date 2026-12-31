#!/bin/sh
# A predictable desktop: solid colour, one terminal. xrdp sessions get Xfce where it is installed.
xterm -geometry 90x24+60+60 -fa Monospace -fs 11 -T "XRD test $(hostname)" &
if [ -n "$XRDP_SESSION" ] && command -v startxfce4 >/dev/null; then exec startxfce4; fi
xsetroot -solid '#1f5fbf'
openbox &
exec sleep infinity
