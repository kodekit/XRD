#!/bin/bash
# Starts the test servers in a Debian 13 virtual machine on a Mac (Homebrew qemu, hardware virtualization).
# usage: vm.sh WORKDIR    ports: 12222 ssh, 13389 xrdp, 13391 shadow, 15901-15904 VNC. Log in with WORKDIR/key.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; work="$1"; mkdir -p "$work/www"; cd "$work"
image=debian-13-genericcloud-amd64.qcow2
[ -f $image ] || curl -fsSL -o $image https://cloud.debian.org/images/cloud/trixie/latest/$image
qemu-img create -q -f qcow2 -b $image -F qcow2 disk.qcow2 12G
[ -f key ] || ssh-keygen -q -t ed25519 -N '' -f key
cp "$here"/{setup,start,session}.sh www/; [ -f shadow-h264 ] && cp shadow-h264 www/
tar -C www -czf www/setup.tgz --exclude setup.tgz .
echo "instance-id: xrd" > www/meta-data; : > www/vendor-data
cat > www/user-data <<YAML
#cloud-config
hostname: debian13
ssh_authorized_keys: ["$(cat key.pub)"]
runcmd:
  - mkdir -p /setup && curl -fsS http://10.0.2.2:8099/setup.tgz | tar -xz -C /setup
  - DESKTOP="xfce4 xfce4-terminal" sh /setup/setup.sh && touch /ready
  - systemd-run --unit xrd-test /start.sh
YAML
python3 -m http.server 8099 --bind 127.0.0.1 --directory www >/dev/null 2>&1 & echo $! > pids
fwd=user,id=n,hostfwd=tcp:127.0.0.1:12222-:22
for p in 3389 3391 5901 5902 5903 5904; do fwd+=",hostfwd=tcp:127.0.0.1:1$p-:$p"; done
qemu-system-x86_64 -accel hvf -cpu host -smp 3 -m 4096 -display none -serial file:serial.log \
  -drive file=disk.qcow2,if=virtio -netdev "$fwd" -device virtio-net-pci,netdev=n \
  -smbios 'type=1,serial=ds=nocloud;s=http://10.0.2.2:8099/' >qemu.log 2>&1 & echo $! >> pids
cat > ssh.sh <<SH
#!/bin/bash
# runs one shell line as user xrd
printf '%s\n' "\$1" | exec ssh -q -i '$work/key' -p 12222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 debian@127.0.0.1 sudo -u xrd sh
SH
chmod +x ssh.sh
for i in $(seq 1 120); do
  if ./ssh.sh 'test -e /ready && pgrep -x x11vnc >/dev/null' 2>/dev/null; then sleep 3; echo "VM ready after $((i * 3)) s"; exit 0; fi
  sleep 3
done
tail -40 serial.log; exit 1
