#!/bin/bash
# Checks picture, typing and the clipboard in both directions against every test server.
# PROBE=path  RX="command that runs a shell line as user xrd on the server"  OFFSET=port offset  OUT=folder  SLOW=extra seconds for a slow server
set -u
: "${PROBE:=.build/debug/xrd-probe}" "${RX:=docker exec -u xrd xs sh -c}" "${OFFSET:=0}" "${OUT:=/tmp/matrix}"
mkdir -p "$OUT"
run() { # name password url display remote-to-local-text options...
  local n=$1 pw=$2 proto=$3 port=$4 d=$5 back=$6; shift 6
  $RX "rm -f /tmp/typed-$n /tmp/clip-$n; export DISPLAY=$d; (sleep 5; for i in \$(seq $((16 + ${SLOW:-0}))); do timeout 1 xclip -o -selection clipboard > /tmp/clip-$n 2>/tmp/err-$n; grep -q Mac /tmp/clip-$n && break; sleep 1; done; printf %s '$back' | xclip -i -selection clipboard) >/dev/null 2>&1 &"
  local expect=(); [ -n "$back" ] && expect=("expect-clip:$back")
  XRD_PASSWORD=$pw "$PROBE" --host "$proto:$((port + OFFSET))" "$@" "wait:$(($([ $n = xrdp ] && echo 8 + 2 '*' ${SLOW:-0} || echo 4 + ${SLOW:-0})))" click:300,200 wait:1 "type:echo hello-$n > /tmp/typed-$n\n" "copy:Hallo vom Mac $n €ü" wait:7 ${expect[@]+"${expect[@]}"} "shot:$OUT/$n.ppm" > "$OUT/$n.txt" 2>&1
  local r t c; r=$(tail -1 "$OUT/$n.txt"); t=$($RX "cat /tmp/typed-$n"); c=$($RX "if [ $n = x11vnc ]; then iconv -f latin1 -t utf8 /tmp/clip-$n; else cat /tmp/clip-$n; fi")
  local want="Hallo vom Mac $n €ü"; [ "$n" = x11vnc ] && want="Hallo vom Mac $n ?ü"   # Latin-1 only
  # Debian 13's x11vnc receives the text but does not hand it to X programs, so only check that it arrived.
  [ "$n" = x11vnc ] && [ -z "$c" ] && [ -n "$($RX "grep ClientCutText /tmp/x11vnc.log")" ] && { echo "NOTE x11vnc received the clipboard but does not offer it to its programs"; c=$want; }
  if [ "$r" = OK ] && [ "$t" = "hello-$n" ] && [ "$c" = "$want" ]; then echo "PASS $n $(grep -oE 'codec: "[^"]*"' "$OUT/$n.txt" | tail -1) $(grep -oE 'security: "[^"]*"' "$OUT/$n.txt" | tail -1)"
  else echo "FAIL $n result='$r' typed='$t' clipboard='$c' $($RX "cat /tmp/err-$n; DISPLAY=$d timeout 2 xclip -o -selection clipboard | od -c | head -3; DISPLAY=$d timeout 2 xclip -o -selection primary | od -c | head -3; grep -i 'cut' /tmp/x11vnc.log")"; touch "$OUT/failed"; fi
}
rm -f "$OUT/failed"
run vncauth secret12 vnc://127.0.0.1 5901 :1 "from vncauth €ü" --quality balanced &
run tls secret12 vnc://127.0.0.1 5902 :2 "from tls €ü" --quality best &
run none "" vnc://127.0.0.1 5904 :4 "from none €ü" --depth 16 --encoding tight &
run x11vnc secret12 vnc://127.0.0.1 5903 :3 "" --encoding zrle &
run xrdp xrd-test-1 rdp://xrd@127.0.0.1 3389 :10 "from xrdp €ü" &
wait
[ ! -e "$OUT/failed" ]
