# Changelog

## 0.1.1 (2027-01-01)
- Fixed: RDP did not connect to Windows from a Mac without Homebrew's OpenSSL. The Windows sign-in (NLA) needs MD4 and RC4, which are
  now built in.
- The error message tells "no answer" apart from "the sign-in failed", and mentions the Local Network permission.
- The online status is checked right after a computer is added or changed.

## 0.1.0 (2026-12-31)
First version.
- RDP (FreeRDP 3.35.1) and VNC sessions in their own windows or tabs, Metal drawing, full screen, fit, native size and zoom
- Text clipboard in both directions, also with Apple Screen Sharing, adaptive quality for VNC, H.264 decoding with VideoToolbox for RDP
- Library with groups, tags, favorites, profiles, import and export; passwords in the Keychain
- Tailscale list, Meshnet import, Bonjour, network scan, Wake on LAN, SSH tunnel, command and file transfer
