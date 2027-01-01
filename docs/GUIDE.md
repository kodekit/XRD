# XRD guide

## Install
Requires macOS 26 on an Intel Mac. Download `XRD-macOS26-Intel` from the latest run under Actions, or build it with
`scripts/build-app.sh` (needs Xcode 26 and Homebrew). The app is not notarized by Apple. A downloaded copy is blocked the first
time: open **System Settings > Privacy & Security** and choose **Open Anyway**. A copy you build yourself opens directly.
macOS asks once whether XRD may use the local network: choose **Allow**. XRD appears under Privacy & Security > Local Network only
after macOS has asked. Before macOS 27.2 nobody can add or remove apps there. After an update of an unsigned build it also asks again
for each saved password, because it treats the new build as another app: choose **Always Allow**.

## Prepare the remote computer
| Computer | What to switch on | Protocol |
|---|---|---|
| Windows Pro, Enterprise or Server | Settings > System > Remote Desktop. Windows Home has no RDP server. | RDP |
| Mac | System Settings > General > Sharing > Screen Sharing. Sign in with the Mac's user name and password. | VNC |
| Debian 13, new session | `sudo apt install xrdp xorgxrdp fuse3` | RDP |
| Debian 13, VNC | `sudo apt install tigervnc-standalone-server`, start it with `-SecurityTypes X509Vnc` | VNC |

GNOME and KDE also have RDP sharing in their settings. They need a Wayland session with H.264 or RemoteFX. This is not tested yet.

## Networks
- **Tailscale**: the list comes from the installed Tailscale app. Add a computer, then connect as usual.
- **Meshnet**: NordVPN gives other Mac apps no device list. Paste Nord names, addresses or the output of `nordvpn meshnet peer list`.
  Traffic uses Meshnet while NordVPN is on. The other device must allow remote access.
- Tailscale and Meshnet both use addresses from 100.64.0.0/10. If both run at once, use names instead of addresses, or switch one off.
- **SSH tunnel**: enter `user@host` in the inspector. XRD uses your keys and known hosts and never asks for an SSH password.

## Keys during a session
Control-Option-Command always belongs to XRD: **F** full screen, **0** fit, **1** native size, **K** send Mac shortcuts on or off,
**C** pause the clipboard, **R** reconnect, **W** disconnect, **Delete** Ctrl-Alt-Delete.
Command acts as Ctrl on Windows and Linux (changeable) and as Command on a Mac. macOS keeps Command-Tab and Command-Space.

## Clipboard
Text only, both directions, up to 8 MB. XRD reads the Mac clipboard only while a session window is in front, and skips entries that
password managers mark as secret. macOS may ask for permission; allow XRD under Privacy & Security > Paste from Other Apps.
Older VNC servers (x11vnc) accept only Western European characters. XRD says so when it replaces something.
The x11vnc of Debian 13 receives text but does not pass it on to its programs. Use TigerVNC or xrdp there.

## Quality
- VNC: XRD lowers the JPEG quality while the network is slow and raises it again, never above the quality you chose.
- RDP: the server measures the network and adapts by itself. Choosing another quality reconnects.

## Security
- RDP and encrypted VNC: XRD shows the certificate's fingerprint once, remembers it, and warns if it changes.
- **Plain VNC passwords and Mac sign-ins protect the password but not the picture or the keys.** The toolbar shows an open lock.
  Use Tailscale, Meshnet or an SSH tunnel for them outside your own network.
- Passwords are in the macOS Keychain. Exports hold no passwords, history or trusted computers.
- Keep remote Macs at macOS 26.6.1 or later, which fixed a serious Screen Sharing flaw (CVE-2026-65400).

## Limits
- Not available: several screens in one RDP session, RealVNC's own sign-in (RA2), VNC sound, files on the clipboard.
- Files: RDP shares one folder as a drive. On Debian 13 it appears in `~/thinclient_drives` if `fuse3` is installed; Ubuntu's xrdp
  is built without this. Other computers use File Transfer (scp over SSH).
- A Mac that has just ended a session sometimes does not answer the next one for a while. XRD then says so after 45 seconds. Try again.
- Remote sound, Wake on LAN and live Meshnet connections are written but not tested end to end.

## Tested for 0.1.1
| What | Result |
|---|---|
| Build and unit tests on macOS 26.7.3, Intel | pass |
| Windows Server 2025: sign-in, picture, typing, resize, clipboard both ways, shared folder both ways | pass |
| Debian 13: xrdp, TigerVNC with password, TLS and no password | pass |
| Debian 13 over Tailscale (private Headscale server), VNC and RDP | pass |
| Mac Screen Sharing on macOS 26: sign-in, picture, click, typing, Command, Option and Control, clipboard both ways | pass |
| Adaptive quality for VNC at 400 KB/s under constant change: Best to Low in 6 s, back to Best 24 s after the load; also at 100 KB/s with small updates | pass |
| **The app** on an Intel Mac against a server with the Windows sign-in (NLA), without OpenSSL files from Homebrew: picture and typing | pass |
| **The app** on an Intel Mac against Debian 13: RDP and VNC with picture, typing, clipboard both ways; H.264; SSH tunnel; wrong password; quality falls on a slow network | pass |

Not tested: the app on a Mac directly against a real Windows computer. GitHub's Macs cannot reach one.

The checks above the last two lines used the command-line client `xrd-probe`, which shares the connection engine with the app.

## Develop
Debian 13: install Swift 6.2 or later and
`cmake ninja-build pkg-config libssl-dev libopenh264-dev libicu-dev zlib1g-dev libturbojpeg0-dev`, then run
`scripts/build-freerdp.sh && swift test`. This covers everything except the app window. The app needs a Mac.

Test servers: `docker build -t xs Tests/servers && docker run -d --name xs --network host --shm-size 1g xs`, then `Tests/matrix.sh`.
GitHub Actions repeats this, tests the app on an Intel Mac with macOS 26, and connects to Screen Sharing and Windows Server.
Screenshots are in the run's artifacts. On the Mac, Debian 13 runs in QEMU without acceleration (`Tests/servers/vm-image.sh` packs
it on Linux, `vm.sh` starts it), because virtualization freezes GitHub's Macs.

To update FreeRDP, change version and commit in `scripts/build-freerdp.sh` and run all tests.
