"""Writes a library for the screenshot test and stores the test passwords in the Keychain. usage: library.py FILE"""
import json, subprocess, sys, uuid

BALANCED = "00000000-0000-0000-0000-000000000002"


def device(name, proto, port, user="", password="", groups=(), tags=(), favorite=False, **more):
    d = dict(id=str(uuid.uuid5(uuid.NAMESPACE_DNS, name)).upper(), name=name, proto=proto, host="127.0.0.1", port=port,
             username=user, domain="", groups=list(groups), tags=list(tags), favorite=favorite, profileID=BALANCED,
             savePassword=True, macAddress="", sshTunnel="", sharedFolder="")
    d.update(more)
    if password:
        subprocess.run(["security", "add-generic-password", "-U", "-A", "-s", "XRD Remote Desktop", "-a", d["id"], "-w", password], check=True)
    return d


devices = [
    device("Debian 13 Desktop", "rdp", 13389, "xrd", "xrd-test-1", ["Office"], ["linux", "xrdp"], True, sharedFolder="/tmp/xrd-test/share"),
    device("Debian H.264", "rdp", 13391, "xrd", "none", ["Servers"], ["linux", "h264"]),
    device("Windows Sign-in", "rdp", 13392, "xrd", "xrd-test-1", ["Servers"], ["nla"]),
    device("Debian VNC", "vnc", 15901, "", "secret12", ["Servers"], ["linux", "tigervnc"]),
    device("Debian VNC over TLS", "vnc", 15902, "", "secret12", ["Servers"], ["linux", "tls"], True),
    device("Debian through SSH", "vnc", 5901, "", "secret12", ["Servers"], ["linux", "ssh"], sshTunnel="xrd-vm"),
    device("Slow Network", "vnc", 15911, "", "secret12", ["Servers"], ["linux", "slow"]),
    device("Mac Screen Sharing", "vnc", 5900, "xrdtest", "Xrd-Mac-2026", ["Home"], ["macos"]),
    device("Wrong Password", "vnc", 15903, "", "incorrect", ["Home"], ["test"]),
]
settings = dict(defaultProtocol="rdp", defaultProfileID=BALANCED, confirmClipboard=False, connectTimeout=15,
                reconnectAttempts=3, requireAuthentication=False, checkStatus=True)
json.dump(dict(version=1, devices=devices, groups=["Office", "Home", "Servers"], profiles=[], recents=[], trusted={}, settings=settings),
          open(sys.argv[1], "w"))
