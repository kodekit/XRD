#!/bin/bash
# Drives the real app against the Debian VM and takes screenshots. usage: app.sh XRD.app VMDIR OUTDIR   (VMDIR - : only the main window)
set -u
here="$(cd "$(dirname "$0")" && pwd)"; app="$1"; vm="$2"; out="$3"; mkdir -p "$out" /tmp/xrd-test
bin="$app/Contents/MacOS/XRD"; lib=/tmp/xrd-test/library.json; in=/tmp/xrd-test/input
export LANG=en_US.UTF-8
swiftc -O "$here/input.swift" -o $in
mkdir -p /tmp/xrd-test/share; echo shared-by-the-mac > /tmp/xrd-test/share/hello.txt
if [ "${GITHUB_ACTIONS:-}" = true ]; then   # a Keychain with a known password, so that the app may read what this script stores
  kc=/tmp/xrd-test/test.keychain-db; security create-keychain -p test $kc; security set-keychain-settings $kc; security unlock-keychain -p test $kc
  security list-keychains -s $kc; security default-keychain -s $kc
fi
python3 "$here/library.py" $lib
[ "${GITHUB_ACTIONS:-}" = true ] && security set-generic-password-partition-list -s "XRD Remote Desktop" -k test \
  -S "apple-tool:,apple:,cdhash:$(codesign -dvvv "$app" 2>&1 | sed -n 's/^CDHash=//p')" $kc >/dev/null
failed=0; ok() { echo "PASS $1"; }; bad() { echo "FAIL $1"; failed=1; }
shot() { screencapture -x "$out/$1.png"; }
ui() { osascript -e "tell application \"System Events\" to tell process \"XRD\" to $1"; }
start() { "$bin" --library $lib "$@" >>"$out/app.log" 2>&1 & pid=$!
  for i in 1 2 3 4 5 6 7 8; do sleep 2; [ "$(ui 'count windows' 2>/dev/null || echo 0)" -gt 0 ] && break; done; ui "set frontmost to true"; sleep 1
  [ "$(ui 'count windows')" -gt 0 ] 2>/dev/null || { bad "no window with: $*"; sample $pid 1 2>/dev/null | sed -n '/Call graph/,/^$/p' | head -40 | cut -c1-220; }; }
stop() { kill -0 $pid 2>/dev/null || bad "the app stopped by itself"; ui 'keystroke "q" using command down'; sleep 1.5; kill $pid 2>/dev/null; wait $pid 2>/dev/null; }

start; ui "set position of window 1 to {200, 80}"; ui "set size of window 1 to {1400, 860}"; sleep 2; $in windows XRD
$in click 700 190; sleep 1; shot 01-library
$in key 40 cmd; sleep 3; shot 02-quick-connect; echo "sheets: $(ui 'count sheets of window 1')"; $in key 53; sleep 1
$in key 43 cmd; sleep 2; shot 03-settings; $in key 13 cmd; sleep 1
$in key 45 cmd; sleep 3; shot 04-new-connection; $in key 53; sleep 1
while read -r y view; do $in click 300 $y; sleep 1.5; shot "view-$view"; done <<LIST   # the sidebar, from top to bottom
404 profiles
436 recents
500 scan
533 bonjour
564 tailscale
596 meshnet
660 wake
692 command
724 transfer
LIST
sleep 2; $in click 1019 409; sleep 2; shot local-network   # macOS asks once for access to the local network: Allow
$in click 300 596; sleep 2; shot view-meshnet
$in click 300 500; sleep 1; shot view-scan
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
# Windows signs in with NLA. Keep OpenSSL's extra files out of reach, because other Macs do not have them.
$vm/ssh.sh "rm -f /tmp/app-nla"; export OPENSSL_MODULES=/nonexistent
start --connect "Windows Sign-in"; $in windows XRD; sleep 8; shot nla-trust; $in key 36; sleep 15
$in type "echo app-nla > /tmp/app-nla
"; for i in $(seq 1 15); do got=$($vm/ssh.sh "cat /tmp/app-nla" 2>&1); [ "$got" = app-nla ] && break; sleep 2; done; sleep 3; shot nla
if [ "$got" = app-nla ]; then ok "Windows sign-in (NLA) in the app, typing after $((i * 2)) s"; else bad "Windows sign-in (NLA) in the app: '$got'"; $vm/ssh.sh "tail -5 /tmp/shadow.log; uptime"; fi
stop; unset OPENSSL_MODULES
if [ "${GITHUB_ACTIONS:-}" = true ]; then   # needs an entry in the user's SSH settings
  mkdir -p ~/.ssh; printf 'Host xrd-vm\n  HostName 127.0.0.1\n  Port 12222\n  User xrd\n  IdentityFile %s/key\n  StrictHostKeyChecking accept-new\n' "$vm" >> ~/.ssh/config
  start --connect "Debian through SSH"; sleep 4; shot ssh-tunnel
  if pgrep -f 'ssh.*xrd-vm' >/dev/null && $vm/ssh.sh "ss -tn state established '( sport = :5901 )' | grep -q 127.0.0.1"; then ok "VNC through an SSH tunnel"; else bad "VNC through an SSH tunnel"; fi
  stop; pgrep -f 'ssh.*xrd-vm' >/dev/null && bad "the tunnel outlived the app"
fi
start --connect "Wrong Password"; sleep 6; shot wrong-password; stop
# Adaptive quality: 50 KB/s and a terminal that prints random text.
python3 "$here/slow.py" 15911 15901 50000 & slow=$!
$vm/ssh.sh "DISPLAY=:1 setsid xterm -geometry 150x45+0+0 -e sh -c 'base64 /dev/urandom' >/dev/null 2>&1 &"
quality() { ui 'get {description, title, help} of every menu button of every group of toolbar 1 of window 1' 2>&1 | grep -oE 'Quality: [A-Za-z]+( [A-Za-z]+)?' | head -1; }
start --connect "Slow Network"; sleep 12; load=$(quality); shot adaptive
$vm/ssh.sh "pkill -f urandom"; sleep 25; after=$(quality)
if [ "$load" = "Quality: Low" ] && [ -n "$after" ] && [ "$after" != "$load" ]; then ok "adaptive quality: '$load' under load, '$after' after it"; else bad "adaptive quality: '$load' under load, '$after' after it"; ui 'get entire contents of toolbar 1 of window 1' | head -c 3000; fi
stop; kill $slow
exit $failed
