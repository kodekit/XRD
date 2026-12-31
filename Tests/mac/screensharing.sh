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
for service in ScreenCapture PostEvent; do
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
  as() { sudo launchctl asuser "$(id -u xrdtest)" sudo -u xrdtest env LANG=$LANG "$@"; }
else as() { "$@"; }; fi
sudo pkill -u xrdtest "Setup Assistant"; sleep 2; as open -a Terminal; sleep 8
run wait:3 "type:echo hello-mac > /tmp/mac-typed\n" wait:2 shot:$out/mac.ppm | tee $out/probe1.txt | tail -3
check "typing" "$(cat /tmp/mac-typed)" hello-mac
printf vorher | as pbcopy
run wait:2 "copy:Von XRD ü" wait:3 > $out/probe2.txt; check "client to Mac clipboard" "$(as pbpaste)" "Von XRD ü"
(sleep 6; printf 'Vom Mac ü' | as pbcopy) & run wait:7 "expect-clip:Vom Mac ü" > $out/probe3.txt; check "Mac to client clipboard" "$(tail -1 $out/probe3.txt)" OK
# Command-A, Command-C in Terminal copies the visible text if the Command key arrives as Command.
printf nothing | as pbcopy
run wait:2 down:55 key:0 key:8 up:55 wait:2 > $out/probe4.txt
if as pbpaste | grep -q hello-mac; then echo "PASS Command key"; else echo "FAIL Command key: $(as pbpaste | head -c 200)"; failed=1; fi
XRD_PASSWORD=wrong run wait:1 | tail -2
grep -hvE '^>' $out/probe*.txt
exit $failed
