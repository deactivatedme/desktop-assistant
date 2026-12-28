#!/bin/bash
# Builds "build/Desktop Assistant.app".
# Set CODESIGN_IDENTITY to sign with a certificate in your keychain, the best way to keep macOS permissions across
# rebuilds. Otherwise the app is signed ad hoc, and Support/remember-permissions decides how macOS recognizes it.
source "$(dirname "$0")/env.sh"

swift build -c release --product DesktopAssistant
bin="$(swift build -c release --show-bin-path)"
app="build/Desktop Assistant.app"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/DesktopAssistant" "$app/Contents/MacOS/"
cp Support/Info.plist "$app/Contents/"
cp Support/AppIcon.icns "$app/Contents/Resources/"
# The hardened runtime stops other programs from injecting code into an app that can control the Mac.
sign=(codesign --force --options runtime --entitlements Support/DesktopAssistant.entitlements --sign "${CODESIGN_IDENTITY:--}")
keeps_permissions="${CODESIGN_IDENTITY:-}"
if [[ -z "$keeps_permissions" && -f Support/remember-permissions ]]; then
  sign+=(--requirements '=designated => identifier "local.desktop-assistant"')
  keeps_permissions=1
fi
"${sign[@]}" "$app"
codesign --verify --strict "$app"
echo "Built $PWD/$app"
[[ -n "$keeps_permissions" ]] || echo "If this replaces an earlier build, choose Settings > Permissions > Reset and ask again in the app."
