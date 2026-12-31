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
limit() { perl -e 'alarm shift; exec @ARGV' "$@"; }   # macOS has no timeout command
run() {   # tries again when the Mac does not answer, which happens now and then after another session has just ended
  for turn in 1 2 3; do
    limit 150 "$probe" --host "vnc://$user@127.0.0.1:5900" "$@" > /tmp/run.txt 2>&1; sleep 10
    grep -q "did not answer in time" /tmp/run.txt || break; echo "no answer, turn $turn" >> /tmp/no-answer; sleep 20
  done; cat /tmp/run.txt; }
failed=0; check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: '$2'"; failed=1; fi; }
# A small program that starts with the remote login and writes down the keys and the clipboard it sees.
swiftc -O "$(dirname "$0")/witness.swift" -o /tmp/witness
sudo tee /Library/LaunchAgents/test.xrd.witness.plist >/dev/null <<'XML'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Label</key><string>test.xrd.witness</string>
<key>ProgramArguments</key><array><string>/tmp/witness</string></array><key>RunAtLoad</key><true/><key>LimitLoadToSessionType</key><string>Aqua</string></dict></plist>
XML
run wait:4 shot:$out/first.ppm | tail -3; limit 20 screencapture -x $out/screen.png
if [ "$user" = xrdtest ] && [ ! -e /tmp/witness-keys ]; then
  # Another account gets its own login window, so sign in there and use that desktop.
  run wait:2 "type:$XRD_PASSWORD\n" wait:20 shot:$out/login.ppm | tail -3
fi
for i in $(seq 1 30); do [ -f /tmp/witness-keys ] && break; sleep 2; done; echo "remote login after $((i * 2)) s"; sleep 8
# With Option held, a client sends the character that the key types (Option-J is U+2206 on a US keyboard).
for i in 1 2 3; do   # a Mac that has just ended a session sometimes does not answer the next one
[ -s /tmp/witness-keys ] && break; echo "try $i"; sleep 10
run wait:3 click:900,600 wait:1 "type:Hello-26_x" sym-down:10020ac sym-up:10020ac wait:1 down:55 key:38 up:55 down:58 wait:0.3 sym-down:1002206 sym-up:1002206 key:123 up:58 wait:0.3 down:59 key:38 up:59 wait:2 shot:$out/mac.ppm | tee $out/probe1.txt | tail -3
done
check "typing, click, Command, Option and Control" "$(cat /tmp/witness-keys)" "<click>Hello-26_x<option-@><command-j><option down><option-j><option-left><control-j>"
run wait:2 "copy:Von XRD ü" wait:3 > $out/probe2.txt; check "client to Mac clipboard" "$(cat /tmp/witness-clip)" "Von XRD ü"
(until grep -q 'wait:9' /tmp/run.txt; do sleep 1; done; sleep 5; printf 'Vom Mac ü €' > /tmp/witness-put) & run wait:9 "expect-clip:Vom Mac ü €" shot:$out/clipboard.ppm > $out/probe3.txt; check "Mac to client clipboard" "$(tail -1 $out/probe3.txt)" OK
XRD_PASSWORD=wrong run wait:1 | tail -2
grep -hvE '^>' $out/probe*.txt; cat /tmp/no-answer 2>/dev/null
exit $failed
