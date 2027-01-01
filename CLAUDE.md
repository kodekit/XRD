# XRD

Native macOS 26 (Intel) remote desktop manager: RDP and VNC, clipboard, adaptive quality, Tailscale and Meshnet.
Swift 5 mode, SwiftUI + AppKit, SwiftPM. FreeRDP is linked statically; the VNC client is our own.

## Commands
- `scripts/build-app.sh` builds `dist/XRD.app` (Mac; installs missing Homebrew build tools)
- `scripts/build-freerdp.sh` builds the pinned FreeRDP into `deps/` (Mac or Linux)
- `swift test` runs the unit tests (Mac or Linux)
- `Tests/matrix.sh` checks picture, typing and clipboard against the servers in `Tests/servers`
- `.build/debug/xrd-probe` without arguments explains the command-line test client

## Map
- `Sources/CXRD` C: sockets, TLS, crypto, FreeRDP session thread
- `Sources/XRDKit` Swift without UI, also builds on Linux: sessions, VNC, library, networks, adaptive quality, key map
- `Sources/XRD` the app: `AppModel` (state), `SessionController` (one per window), `RemoteView` (Metal + input)
- `Tests/mac/screensharing.sh` and `Tests/windows` change system settings: GitHub runners only

## Rules
- No pull requests. Work on a new branch per version, test locally or on the runner with screenshots, then push.
- GitHub's Mac sometimes freezes in the Screen Sharing test. Run only that job again (`rerun-failed-jobs`).
- Never call something working that was not tested. Put limits in `docs/GUIDE.md`.
- Passwords live only in the Keychain. Never log them, or clipboard text.
- Never open VNC ports in the background: TigerVNC locks out an address after a few connections without sign-in.
- Every length that a server sends is checked before it is used (`RFBStream`, `RFBDecoder`).
- LibVNCClient is GPL, so do not add it.
- The app may use only files inside its bundle. Test RDP with `OPENSSL_MODULES=/nonexistent`: a build machine has OpenSSL files that other Macs lack.
- A new non-optional field in `Library`, `Device` or `SessionOptions` makes old library files unreadable. Make it optional or migrate.
- Update `CHANGELOG.md` and the version in `Info.plist` with each version.
