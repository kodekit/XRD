#!/bin/sh
# A predictable desktop: solid colour, one terminal.
xsetroot -solid '#1f5fbf'
openbox &
xterm -geometry 90x24+60+60 -fa Monospace -fs 11 -T "XRD test $(hostname)" &
exec sleep infinity
