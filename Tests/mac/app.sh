#!/bin/bash
# Drives the real app against the Debian VM and takes screenshots. usage: app.sh XRD.app VMDIR OUTDIR   (VMDIR - : only the main window)
set -u
here="$(cd "$(dirname "$0")" && pwd)"; app="$1"; vm="$2"; out="$3"; mkdir -p "$out" /tmp/xrd-test
bin="$app/Contents/MacOS/XRD"; lib=/tmp/xrd-test/library.json; in=/tmp/xrd-test/input
export LANG=en_US.UTF-8
swiftc -O "$here/input.swift" -o $in
mkdir -p /tmp/xrd-test/share; echo shared-by-the-mac > /tmp/xrd-test/share/hello.txt
python3 "$here/library.py" $lib
failed=0; ok() { echo "PASS $1"; }; bad() { echo "FAIL $1"; failed=1; }
shot() { screencapture -x "$out/$1.png"; }
ui() { osascript -e "tell application \"System Events\" to tell process \"XRD\" to $1"; }
start() { "$bin" --library $lib "$@" >>"$out/app.log" 2>&1 & pid=$!; sleep 4; ui "set frontmost to true"; sleep 1; }
stop() { kill -0 $pid 2>/dev/null || bad "the app stopped by itself"; ui 'keystroke "q" using command down'; sleep 1.5; kill $pid 2>/dev/null; wait $pid 2>/dev/null; }

start; ui "set position of window 1 to {200, 80}"; ui "set size of window 1 to {1400, 860}"; sleep 2; $in windows XRD
$in click 700 190; sleep 1; shot 01-library
$in key 40 cmd; sleep 1; shot 02-quick-connect; $in key 53; sleep 1
$in key 43 cmd; sleep 2; shot 03-settings; $in key 13 cmd; sleep 1
$in key 45 cmd; sleep 1.5; shot 04-new-connection; $in key 53; sleep 1
row=0
for view in profiles recents scan bonjour tailscale meshnet wake command transfer; do   # the sidebar, from top to bottom
  ui "select (first row of outline 1 of scroll area 1 of group 1 of splitter group 1 of group 1 of window 1 whose value of static text 1 of UI element 1 contains \"$(case $view in profiles) echo Profiles;; recents) echo Recent;; scan) echo Scan;; bonjour) echo Bonjour;; tailscale) echo Tailscale;; meshnet) echo Meshnet;; wake) echo Wake;; command) echo Command;; transfer) echo Transfer;; esac)\")" 2>&1 | head -2
  sleep 1.2; shot "view-$view"
done
ui 'get entire contents of window 1' 2>/dev/null | tr ',' '\n' | grep -iE "outline|row|sidebar" | head -20
stop
[ "$vm" = - ] && exit $failed

session() { # device tag display
  $vm/ssh.sh "rm -f /tmp/app-$2"; printf 'Vom Mac %s €ü' "$2" | pbcopy
  start --connect "$1"; sleep 3; $in windows XRD; shot "$2-0"
  $in key 36; sleep 9   # the default button, "Trust and Connect"
  $vm/ssh.sh "DISPLAY=$3 xdotool search --name 'XRD test' windowactivate --sync windowfocus"; sleep 1
  $in type "echo app-$2 > /tmp/app-$2
"; sleep 1.5
  got=$($vm/ssh.sh "cat /tmp/app-$2" 2>&1); if [ "$got" = "app-$2" ]; then ok "$2 typing in the app"; else bad "$2 typing in the app: '$got'"; fi
  got=$($vm/ssh.sh "DISPLAY=$3 timeout 3 xclip -o -selection clipboard"); if [ "$got" = "Vom Mac $2 €ü" ]; then ok "$2 Mac to remote clipboard"; else bad "$2 Mac to remote clipboard: '$got'"; fi
  $vm/ssh.sh "printf %s 'Vom Server $2 €ü' | DISPLAY=$3 xclip -i -selection clipboard >/dev/null 2>&1"; sleep 2
  got=$(pbpaste); if [ "$got" = "Vom Server $2 €ü" ]; then ok "$2 remote to Mac clipboard"; else bad "$2 remote to Mac clipboard: '$got'"; fi
  shot "$2-1"
}
session "Debian 13 Desktop" rdp :10
got=$($vm/ssh.sh 'cat ~/thinclient_drives/*/hello.txt' 2>&1); if [ "$got" = shared-by-the-mac ]; then ok "shared folder"; else bad "shared folder: '$got'"; fi
stop
session "Debian VNC over TLS" vnc :2; stop
start --connect "Debian H.264"; sleep 2; $in key 36; sleep 6; shot h264; stop
if [ "${GITHUB_ACTIONS:-}" = true ]; then   # needs an entry in the user's SSH settings
  mkdir -p ~/.ssh; printf 'Host xrd-vm\n  HostName 127.0.0.1\n  Port 12222\n  User debian\n  IdentityFile %s/key\n  StrictHostKeyChecking accept-new\n' "$vm" >> ~/.ssh/config
  start --connect "Debian through SSH"; sleep 4; shot ssh-tunnel
  if pgrep -f 'ssh.*xrd-vm' >/dev/null && $vm/ssh.sh "ss -tn state established '( sport = :5901 )' | grep -q 127.0.0.1"; then ok "VNC through an SSH tunnel"; else bad "VNC through an SSH tunnel"; fi
  stop; pgrep -f 'ssh.*xrd-vm' >/dev/null && bad "the tunnel outlived the app"
fi
start --connect "Wrong Password"; sleep 6; shot wrong-password; stop
# Adaptive quality: 100 KB/s and a terminal that prints random text.
python3 "$here/slow.py" 15911 15901 100000 & slow=$!
$vm/ssh.sh "DISPLAY=:1 setsid xterm -geometry 150x45+0+0 -e sh -c 'base64 /dev/urandom' >/dev/null 2>&1 &"
quality() { ui 'get {description, title, help} of every menu button of toolbar 1 of window 1' 2>&1 | grep -oE 'Quality: [A-Za-z]+( [A-Za-z]+)?' | head -1; }
start --connect "Slow Network"; first=$(quality); sleep 12; now=$(quality); shot adaptive
if [ "$first" != "$now" ] && [ -n "$now" ]; then ok "adaptive quality went from '$first' to '$now'"; else bad "adaptive quality: '$first' to '$now'"; ui 'get entire contents of toolbar 1 of window 1' | head -c 3000; fi
$vm/ssh.sh "pkill -f urandom"; sleep 25; echo "after the load: $(quality)"; stop; kill $slow
exit $failed
