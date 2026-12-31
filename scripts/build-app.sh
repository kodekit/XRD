#!/usr/bin/env bash
# Builds dist/XRD.app (release, signed for this Mac only).
set -euo pipefail
cd "$(dirname "$0")/.."
command -v brew >/dev/null || { echo "Homebrew is needed for the build tools: https://brew.sh" >&2; exit 1; }
for f in cmake ninja pkgconf openssl@3; do brew list --versions "$f" >/dev/null || brew install "$f"; done
scripts/build-freerdp.sh
swift build -c release --product XRD
app=dist/XRD.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/"
cp "$(swift build -c release --show-bin-path)/XRD" "$app/Contents/MacOS/"
cp THIRD_PARTY.txt "$app/Contents/Resources/"
codesign --force --options runtime --sign "${CODESIGN_IDENTITY:--}" "$app"
codesign --verify --strict "$app"
# Only system libraries may remain, or the app would not start on another Mac.
if otool -L "$app/Contents/MacOS/XRD" | tail -n +2 | grep -vE '^\s*(/usr/lib/|/System/)'; then echo "unexpected library" >&2; exit 1; fi
echo "Built $PWD/$app"
