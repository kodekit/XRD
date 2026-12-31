#!/bin/bash
# Runs in WSL on the Windows runner and connects to the Windows host.
mkdir -p out; chmod +x in/xrd-probe
host=$(ip route | awk '/default/{print $3; exit}')
for h in $host 127.0.0.1; do timeout 3 bash -c "</dev/tcp/$h/3389" 2>/dev/null && break; done
export WLOG_FILTER=com.freerdp.channels.cliprdr.client:TRACE
export XRD_PASSWORD='Remote-Pw-2026!'
# The first sign-in creates the user's profile, which takes a while.
in/xrd-probe --host "rdp://xrd@$h:3389" wait:45 shot:out/windows-1.ppm "type:hello-windows\n" wait:2 "copy:Von XRD €ü" wait:3 "type:powershell get-clipboard\n" wait:6 "type:powershell set-clipboard von-win\n" wait:5 shot:out/windows-2.ppm "expect-clip:Von Windows €ü" shot:out/windows-4.ppm stats
r=$?
in/xrd-probe --host "rdp://xrd@$h:3389" wait:5 "size:1600x1000" "expect-size:1600x1000" wait:3 shot:out/windows-3.ppm; r2=$?
exit $((r | r2))
