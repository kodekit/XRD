#!/bin/bash
# Checks the VNC client against Apple's own Screen Sharing on this Mac. ONLY for throwaway machines:
# it switches Screen Sharing on and adds an administrator. usage: screensharing.sh PROBE OUTDIR
set -u
[ "${GITHUB_ACTIONS:-}" = true ] || { echo "refused: run this only on a GitHub runner" >&2; exit 2; }
probe="$1"; out="$2"; mkdir -p "$out"; export LANG=en_US.UTF-8 XRD_PASSWORD='Xrd-Mac-2026'
sudo sysadminctl -addUser xrdtest -fullName "XRD Test" -password "$XRD_PASSWORD" -admin 2>&1 | tail -1
sudo /System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/Resources/kickstart -activate -configure -access -on -privs -all -restart -agent >/dev/null
sudo launchctl enable system/com.apple.screensharing; sudo launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist 2>/dev/null
sleep 4
run() { "$probe" --host "vnc://xrdtest@127.0.0.1:5900" "$@" 2>&1; }
failed=0; check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: '$2'"; failed=1; fi; }
rm -f /tmp/mac-typed; open -a Terminal; sleep 5
run wait:6 shot:$out/first.ppm | tail -12; screencapture -x $out/screen.png
run wait:3 "type:echo hello-mac > /tmp/mac-typed\n" wait:2 shot:$out/mac.ppm | tee $out/probe1.txt | tail -4
check "typing" "$(cat /tmp/mac-typed)" hello-mac
printf vorher | pbcopy
run wait:2 "copy:Von XRD €ü" wait:3 > $out/probe2.txt; check "client to Mac clipboard" "$(pbpaste)" "Von XRD €ü"
(sleep 4; printf 'Vom Mac €ü' | pbcopy) & run wait:7 "expect-clip:Vom Mac €ü" > $out/probe3.txt; check "Mac to client clipboard" "$(tail -1 $out/probe3.txt)" OK
# Command-A, Command-C in Terminal copies the visible text if the Command key arrives as Command.
printf nothing | pbcopy
run wait:2 down:55 key:0 key:8 up:55 wait:2 > $out/probe4.txt
if pbpaste | grep -q hello-mac; then echo "PASS Command key"; else echo "FAIL Command key: $(pbpaste | head -c 200)"; failed=1; fi
XRD_PASSWORD=wrong run wait:1 | tail -2
cat $out/probe*.txt | grep -vE '^>'
exit $failed
