#!/bin/bash
# Starts the test servers in an emulated machine, for computers without Docker such as GitHub's Macs. Needs qemu.
# (Virtualization on GitHub's Macs is virtualization inside virtualization. It loses packets or freezes the Mac.)
# usage: vm.sh WORKDIR    WORKDIR has the files of vm-image.sh. Log in with WORKDIR/key.
# ports on 127.0.0.1: 12222 ssh, 13389 xrdp, 13391 shadow, 13392 shadow with NLA, 15901-15904 VNC
set -euo pipefail
cd "$1"; work="$PWD"
[ -f disk.raw ] || gunzip disk.raw.gz
[ -f key ] || ssh-keygen -q -t ed25519 -N '' -f key
ports="hostfwd=tcp:127.0.0.1:12222-192.168.64.50:22"
for p in 3389 3391 3392 5901 5902 5903 5904; do ports+=",hostfwd=tcp:127.0.0.1:1$p-192.168.64.50:$p"; done
qemu-system-x86_64 -accel tcg,thread=multi -cpu max -smp 3 -m 3072 -display none -kernel vmlinuz -initrd initrd \
  -append "root=/dev/vda rw console=hvc0 init=/vm-init xrdkey=$(base64 < key.pub | tr -d '\n')" \
  -drive file=disk.raw,format=raw,if=virtio,cache=unsafe -netdev "user,id=n,net=192.168.64.0/24,host=192.168.64.1,$ports" \
  -device virtio-net-pci,netdev=n -device virtio-serial-pci -chardev file,id=c,path=serial.log -device virtconsole,chardev=c \
  >qemu.log 2>&1 </dev/null & echo $! > pids
cat > ssh.sh <<SH
#!/bin/bash
# runs one shell line as user xrd
printf '%s\n' "\$1" | exec ssh -F /dev/null -q -i '$work/key' -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o BatchMode=yes -p 12222 xrd@127.0.0.1 sh
SH
chmod +x ssh.sh
for i in $(seq 1 120); do
  # Ready when every desktop shows its terminal; then let the start programs finish.
  if ./ssh.sh 'pgrep -x x11vnc >/dev/null && for d in 1 2 3 4 5; do DISPLAY=:$d xdotool search --onlyvisible --class xterm >/dev/null || exit 1; done' 2>/dev/null; then sleep 25; echo "ready after $SECONDS s"; exit 0; fi
  sleep 2
done
cat qemu.log; tail -c 5000 serial.log; exit 1
