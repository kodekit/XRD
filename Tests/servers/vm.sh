#!/bin/bash
# Starts the test servers in a Debian 13 virtual machine on a Mac, with Apple's Virtualization framework.
# usage: vm.sh WORKDIR    ports: 12222 ssh, 13389 xrdp, 13391 shadow, 15901-15904 VNC. Log in with WORKDIR/key.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; work="$1"; mkdir -p "$work/seed"; cd "$work"
image=debian-13-genericcloud-amd64
[ -f disk.raw ] || curl -fsSL https://cloud.debian.org/images/cloud/trixie/latest/$image.tar.xz | tar -xJ
truncate -s 12G disk.raw 2>/dev/null || python3 -c 'import os; os.truncate("disk.raw", 12 << 30)'
[ -f key ] || ssh-keygen -q -t ed25519 -N '' -f key
cp "$here"/{setup,start,session}.sh seed/; [ -f shadow-h264 ] && cp shadow-h264 seed/
tar -C seed -czf setup.tgz . && rm seed/* && mv setup.tgz seed/
printf 'instance-id: xrd\nlocal-hostname: debian13\npublic-keys: ["%s"]\n' "$(cat key.pub)" > seed/meta-data
cat > seed/user-data <<YAML
#cloud-config
output: {all: '| tee -a /var/log/cloud-init-output.log /dev/hvc0'}
ssh_authorized_keys: ["$(cat key.pub)"]
runcmd:
  - mkdir -p /setup /seed && mount LABEL=cidata /seed && tar -xzf /seed/setup.tgz -C /setup
  - DESKTOP="xfce4 xfce4-terminal" sh /setup/setup.sh && touch /ready
  - systemd-run --unit xrd-test /start.sh
YAML
rm -f seed.iso; hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o seed.iso seed
swiftc -O "$here/vm.swift" -o vm
cat > vm.entitlements <<'XML'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>com.apple.security.virtualization</key><true/></dict></plist>
XML
codesign -s - -f --entitlements vm.entitlements vm
./vm disk.raw seed.iso serial.log >vm.log 2>&1 & echo $! > pids
cat > ssh.sh <<SH
#!/bin/bash
# runs one shell line as user xrd
printf '%s\n' "\$1" | exec ssh -q -i '$work/key' -p 12222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 debian@127.0.0.1 sudo -u xrd sh
SH
chmod +x ssh.sh
address() { sed -n 's/.*ip_address=//p' /var/db/dhcpd_leases 2>/dev/null | head -1 || true; }
for i in $(seq 1 30); do ip=$(address); [ -n "$ip" ] && nc -z -G 2 "$ip" 22 2>/dev/null && break; sleep 2; done
echo "VM address: ${ip:-none} after $((i * 2)) s"
[ -n "$ip" ] || { cat vm.log; tail -40 serial.log; exit 1; }
forward=(-L "12222:$ip:22"); for p in 3389 3391 5901 5902 5903 5904; do forward+=(-L "1$p:$ip:$p"); done
for i in $(seq 1 60); do   # cloud-init installs the key a little after sshd starts
  ssh -f -N -i key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ExitOnForwardFailure=yes -o BatchMode=yes "${forward[@]}" "debian@$ip" 2>ssh.log && break; sleep 3
done
for i in $(seq 1 130); do
  if ./ssh.sh 'test -e /ready && pgrep -x x11vnc >/dev/null' 2>/dev/null; then sleep 3; echo "VM ready after $((i * 3)) s"; exit 0; fi
  sleep 3
done
cat ssh.log vm.log; tail -c 5000 serial.log
ssh -i key -p 12222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 debian@127.0.0.1 'sudo tail -30 /var/log/cloud-init-output.log' || true
exit 1
