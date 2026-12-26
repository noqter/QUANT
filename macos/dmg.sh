#!/bin/bash
# Make a local test disk image. Does not install, notarize or publish the app.
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-$PWD/dist/macos/QUANT.app}"
image="${2:-$PWD/dist/macos/QUANT-macOS-Alpha.dmg}"
if [[ ! -d "$app" || "${image##*.}" != dmg || -e "$image" || -L "$image" ]]; then
    echo "Usage: macos/dmg.sh [path/to/QUANT.app] [new/file.dmg]" >&2
    exit 1
fi
if [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")" != org.quant-community.mac.alpha ]]; then
    echo "Expected the QUANT macOS Alpha bundle." >&2
    exit 1
fi
codesign --verify --strict --deep "$app"
"$app/Contents/MacOS/QUANT" --check-package
mkdir -p "$(dirname "$image")"
stage="$(mktemp -d "$(dirname "$image")/.quant-image.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/volume"
ditto "$app" "$stage/volume/QUANT.app"
codesign --verify --strict --deep "$stage/volume/QUANT.app"
ln -s /Applications "$stage/volume/Applications"
hdiutil create -quiet -volname 'QUANT macOS Alpha' -srcfolder "$stage/volume" \
    -format UDZO -fs HFS+ "$stage/quant.dmg"
hdiutil verify -quiet "$stage/quant.dmg"
mv -n "$stage/quant.dmg" "$image"
test ! -e "$stage/quant.dmg"
echo "Verified: $image"
