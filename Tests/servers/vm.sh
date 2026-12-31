#!/bin/bash
# Starts the test servers in a virtual machine on a Mac, with Apple's Virtualization framework.
# usage: vm.sh WORKDIR    WORKDIR has the files of vm-image.sh. Log in with WORKDIR/key.
# ports on 127.0.0.1: 12222 ssh, 13389 xrdp, 13391 shadow, 15901-15904 VNC
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; cd "$1"; work="$PWD"; ip=192.168.64.50
say() { echo "$SECONDS s: $*"; }
[ -f disk.raw ] || gunzip disk.raw.gz
say unpacked
[ -f key ] || ssh-keygen -q -t ed25519 -N '' -f key
swiftc -O "$here/vm.swift" -o vm
cat > vm.entitlements <<'XML'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>com.apple.security.virtualization</key><true/></dict></plist>
XML
say compiled
codesign -s - -f --entitlements vm.entitlements vm
nice -n 10 ./vm . "root=/dev/vda rw console=hvc0 init=/vm-init xrdkey=$(base64 < key.pub | tr -d '\n')" >vm.log 2>&1 & echo $! > pids
options="-q -i '$work/key' -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o ServerAliveInterval=3 -o ServerAliveCountMax=3 -o BatchMode=yes"
cat > ssh.sh <<SH
#!/bin/bash
# runs one shell line as user xrd
printf '%s\n' "\$1" | exec ssh $options -p 12222 xrd@127.0.0.1 sh
SH
chmod +x ssh.sh
forward="-L 12222:$ip:22"; for p in 3389 3391 5901 5902 5903 5904; do forward+=" -L 1$p:$ip:$p"; done
for i in $(seq 1 20); do eval "ssh $options -f -N -o ExitOnForwardFailure=yes $forward xrd@$ip >ssh.log 2>&1 </dev/null" && break; say "no SSH yet: $(tail -1 ssh.log)"; sleep 2; done
say "SSH is up"
for i in $(seq 1 30); do
  if ./ssh.sh 'pgrep -x x11vnc >/dev/null' 2>/dev/null; then sleep 4; echo "VM ready after $SECONDS s"; exit 0; fi
  sleep 2
done
cat vm.log ssh.log; tail -c 6000 serial.log; exit 1
