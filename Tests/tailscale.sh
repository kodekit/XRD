#!/bin/bash
# Real Tailscale test without an account: a private control server (Headscale), this machine and the test
# servers in one tailnet. XRD must list the computer and connect to it by its tailnet name. Needs sudo and Docker.
# usage: tailscale.sh PROBE    (GitHub runner or a throwaway Linux machine: it changes this machine's network)
set -euo pipefail
probe=$1; dir=$(mktemp -d); mkdir "$dir/etc" "$dir/lib"
tag=$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/juanfont/headscale/releases/latest | sed 's|.*/v||')
curl -fsSL "https://raw.githubusercontent.com/juanfont/headscale/v$tag/config-example.yaml" -o "$dir/etc/config.yaml"
ip=$(ip -4 route get 1.1.1.1 | grep -oP 'src \K\S+')
sed -i "s|^server_url:.*|server_url: http://$ip:8085|; s|^listen_addr:.*|listen_addr: 0.0.0.0:8085|; s|base_domain:.*|base_domain: tail.test|" "$dir/etc/config.yaml"
docker run -d --name headscale --network host -v "$dir/etc:/etc/headscale" -v "$dir/lib:/var/lib/headscale" "headscale/headscale:$tag" serve >/dev/null
hs() { docker exec headscale headscale "$@"; }
for i in $(seq 1 20); do hs users list >/dev/null 2>&1 && break; sleep 1; done
hs users create xrd >/dev/null
key=$(hs preauthkeys create --user 1 --reusable -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')
curl -fsSL https://tailscale.com/install.sh | sh >/dev/null 2>&1
sudo ln -sf "$(command -v tailscale)" /usr/local/bin/tailscale
sudo tailscale up --login-server "http://$ip:8085" --authkey "$key" --hostname runner
# The test servers sit on their own Docker network and join with their own Tailscale.
docker run -d --name peer --hostname debian13 --shm-size 1g --cap-add NET_ADMIN --device /dev/net/tun xs >/dev/null
docker run -d --name peer-ts --network container:peer --cap-add NET_ADMIN --device /dev/net/tun \
  -e TS_AUTHKEY="$key" -e TS_EXTRA_ARGS="--login-server=http://$ip:8085" -e TS_USERSPACE=false -e TS_HOSTNAME=debian13 tailscale/tailscale >/dev/null
sleep 12
"$probe" --tailscale 1 | tee "$dir/list"
host=$(awk '$1 == "debian13" {print $2}' "$dir/list")
[ -n "$host" ] || { docker logs --tail 20 peer-ts; exit 1; }
XRD_PASSWORD=secret12 "$probe" --host "vnc://$host:5902" wait:2 "shot:$dir/a.ppm" | tail -2 | grep -x OK && echo "PASS VNC over Tailscale to $host"
XRD_PASSWORD=xrd-test-1 "$probe" --host "rdp://xrd@$host" wait:3 "shot:$dir/b.ppm" | tail -2 | grep -x OK && echo "PASS RDP over Tailscale to $host"
