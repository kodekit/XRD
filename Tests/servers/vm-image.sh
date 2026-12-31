#!/bin/bash
# Packs the test servers as a bootable disk for vm.sh. Linux with Docker and sudo. usage: vm-image.sh OUTDIR
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; mkdir -p "$1"; out="$(cd "$1" && pwd)"
: "${BASE:=debian:13}" "${KERNEL:=linux-image-cloud-amd64}"
docker build -q -t xrd-vm-servers --build-arg BASE="$BASE" --build-arg DESKTOP="xfce4 xfce4-terminal" "$here"
docker build -q -t xrd-vm - <<DOCKER
FROM xrd-vm-servers
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends $KERNEL initramfs-tools openssh-server iproute2 kmod >/dev/null
DOCKER
root=$(mktemp -d); id=$(docker create xrd-vm)
docker export "$id" | sudo tar -x -C "$root"; docker rm "$id" >/dev/null
sudo install -m 755 "$here/vm-init" "$root/vm-init"
sudo sh -c "cat $root/boot/vmlinuz-*" > "$out/vmlinuz"; sudo sh -c "cat $root/boot/initrd.img-*" > "$out/initrd"
sudo rm -rf "$root"/boot/* "$root/.dockerenv"
rm -f "$out/disk.raw"; sudo mke2fs -q -t ext4 -d "$root" "$out/disk.raw" 4G; sudo chown "$(id -u)" "$out/disk.raw"
sudo rm -rf "$root"; gzip -1 -f "$out/disk.raw"; ls -lh "$out"
