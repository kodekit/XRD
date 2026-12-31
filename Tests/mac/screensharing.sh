#!/bin/bash
# Checks the VNC client against Apple's own Screen Sharing on this Mac. ONLY for throwaway machines:
# it switches Screen Sharing on and adds an administrator. usage: screensharing.sh PROBE OUTDIR
set -u
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "refused: run this only on a GitHub runner" >&2; exit 2; }
probe="$1"; out="$2"; mkdir -p "$out"; export LANG=en_US.UTF-8 XRD_PASSWORD='Xrd-Mac-2026'
sudo sysadminctl -addUser xrdtest -fullName "XRD Test" -password "$XRD_PASSWORD" -admin 2>&1 | tail -1
sudo touch /Users/xrdtest/.skipbuddy   # no setup questions at the first sign-in
sudo sysadminctl -adminUser xrdtest -adminPassword "$XRD_PASSWORD" -resetPasswordFor "$USER" -newPassword "$XRD_PASSWORD" 2>&1 | tail -2
sleep 3
user=$USER; dscl . -authonly "$USER" "$XRD_PASSWORD" >/dev/null 2>&1 || user=xrdtest
echo "signing in as $user"
sudo /System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/Resources/kickstart -activate -configure -access -on -privs -all -restart -agent >/dev/null
# Without these two permissions macOS sends a black screen and ignores the keyboard. People grant them by
# switching on Screen Sharing in System Settings, which a script cannot do.
for service in ScreenCapture PostEvent ListenEvent Accessibility; do
  sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version) VALUES ('kTCCService$service', 'com.apple.screensharing.agent', 0, 2, 4, 1)"
done
sudo launchctl enable system/com.apple.screensharing; sudo launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist 2>/dev/null
sleep 4
run() { "$probe" --host "vnc://$user@127.0.0.1:5900" "$@" 2>&1; sleep 4; }
failed=0; check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: '$2'"; failed=1; fi; }
rm -f /tmp/mac-typed; open -a Terminal; sleep 5
run wait:4 shot:$out/first.ppm | tail -3; screencapture -x $out/screen.png
if [ "$user" = xrdtest ]; then
  # Another account gets its own login window, so sign in there and use that desktop.
  run wait:2 "type:$XRD_PASSWORD\n" wait:20 shot:$out/login.ppm | tail -3
fi
# From here on everything happens through the client. In the Finder, Command-Shift-U opens the Utilities folder
# and Command-O opens Terminal, so this also proves the Command key. Results are left in /tmp.
printf '%s\n' 'pbpaste > /tmp/mac-clip' > /tmp/get.sh; printf '%s\n' "printf 'Vom Mac ü' | pbcopy" > /tmp/put.sh; chmod 644 /tmp/get.sh /tmp/put.sh
sleep 25; sudo pkill -u xrdtest "Setup Assistant"; sleep 2
run wait:5 click:900,600 wait:1 down:55 down:56 key:32 up:56 up:55 wait:4 type:term wait:1 shot:$out/finder.ppm down:55 key:31 up:55 wait:8 \
  "type:echo hello-mac > /tmp/mac-typed\n" wait:2 shot:$out/mac.ppm | tee $out/probe1.txt | tail -3
check "typing and Command key" "$(cat /tmp/mac-typed)" hello-mac
run wait:2 "copy:Von XRD ü" wait:3 "type:sh /tmp/get.sh\n" wait:3 > $out/probe2.txt; check "client to Mac clipboard" "$(cat /tmp/mac-clip)" "Von XRD ü"
run wait:2 "type:sh /tmp/put.sh\n" wait:3 "expect-clip:Vom Mac ü" shot:$out/clipboard.ppm > $out/probe3.txt; check "Mac to client clipboard" "$(tail -1 $out/probe3.txt)" OK
XRD_PASSWORD=wrong run wait:1 | tail -2
grep -hvE '^>' $out/probe*.txt
echo "--- log"; log show --last 6m --style compact --predicate '(process CONTAINS[c] "screensharing" OR process == "tccd") AND (eventMessage CONTAINS[c] "PostEvent" OR eventMessage CONTAINS[c] "control" OR eventMessage CONTAINS[c] "event" OR eventMessage CONTAINS[c] "clipboard" OR eventMessage CONTAINS[c] "pasteboard")' 2>/dev/null | grep -i screensharing | cut -c1-330 | awk '!seen[substr($0,60)]++' | head -70
ps aux | grep -iE "screenshar|loginwindow|Finder.app" | grep -v grep | cut -c1-150
exit $failed
