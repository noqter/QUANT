#!/bin/sh
# Builds target/QUANT.app. Usage: packaging/macos/bundle.sh [debug] [universal] [zip] [dmg]
# `universal` makes one app for Apple silicon and Intel, otherwise it is only for a Mac like this one.
# QUANT_SIGN_IDENTITY picks the signing identity. The default is ad-hoc, for a debug build the
# development certificate of this Mac: macOS forgets the permissions of an ad-hoc app with every build.
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
profile=release pack= targets=
for arg in "$@"; do
    case $arg in
        debug) profile=debug ;;
        universal) targets="--target aarch64-apple-darwin --target x86_64-apple-darwin" ;;
        zip | dmg) pack="$pack $arg" ;;
        *) echo "usage: $0 [debug] [universal] [zip] [dmg]" >&2; exit 2 ;;
    esac
done
identity=${QUANT_SIGN_IDENTITY:-}
if [ -z "$identity" ] && [ $profile = debug ]; then
    identity=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)".*/\1/p' | head -n 1)
fi
identity=${identity:--}
target=${CARGO_TARGET_DIR:-$root/target}
version=$(sed -n 's/^version *= *"\([^"]*\)".*/\1/p' "$root/Cargo.toml" | head -n 1)

flag=
if [ $profile = release ]; then
    flag=--release
    # Panic messages would otherwise carry the builder's home folder.
    export RUSTFLAGS="--remap-path-prefix=$HOME=/build ${RUSTFLAGS:-}"
fi
(cd "$root" && ${CARGO:-cargo} build --locked $flag $targets --bin quant-mac)

app=$target/QUANT.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/tools"
if [ -n "$targets" ]; then
    lipo -create -output "$app/Contents/MacOS/QUANT" "$target/aarch64-apple-darwin/$profile/quant-mac" "$target/x86_64-apple-darwin/$profile/quant-mac"
else
    cp "$target/$profile/quant-mac" "$app/Contents/MacOS/QUANT"
fi
cp "$root/packaging/macos/Info.plist" "$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$app/Contents/Info.plist"
cp -R "$root/packaging/macos/en.lproj" "$root/packaging/macos/cs.lproj" "$root/packaging/macos/QUANT.icns" "$app/Contents/Resources/"
cp "$root/LICENSE" "$root/THIRD_PARTY.md" "$app/Contents/Resources/"
cp "$root/ui/mcp.cjs" "$root/ui/en.json" "$app/Contents/Resources/tools/"
cp "$root"/tools/*-LICENSE.txt "$app/Contents/Resources/tools/"
# Only listed files go in, so nothing private from tools/ can slip into a package.
for name in ffmpeg ffprobe node yt-dlp libonnxruntime.dylib; do
    if [ -f "$root/tools/$name" ]; then
        cp "$root/tools/$name" "$app/Contents/Resources/tools/$name"
    else
        echo "warning: tools/$name is missing, the package will not contain it" >&2
    fi
done

# Inside out: nested code first, the bundle last.
stamp=
case $identity in - | "Apple Development"*) stamp=--timestamp=none ;; esac
sign() { codesign --force --options runtime $stamp --sign "$identity" "$@"; }
tools=$app/Contents/Resources/tools
for name in ffmpeg ffprobe libonnxruntime.dylib; do
    [ ! -f "$tools/$name" ] || sign "$tools/$name"
done
for name in node yt-dlp; do
    [ ! -f "$tools/$name" ] || sign --entitlements "$root/packaging/macos/$name.entitlements" "$tools/$name"
done
sign --entitlements "$root/packaging/macos/app.entitlements" "$app"
codesign --verify --deep --strict "$app"
echo "$app"

for kind in $pack; do
    # The updater looks for exactly QUANT-macOS.zip.
    out=$target/QUANT-macOS.$kind
    rm -f "$out"
    if [ "$kind" = zip ]; then
        ditto -c -k --keepParent "$app" "$out"
    else
        hdiutil create -quiet -volname QUANT -srcfolder "$app" -format UDZO "$out"
    fi
    (cd "$target" && shasum -a 256 "QUANT-macOS.$kind" > "QUANT-macOS.$kind.sha256")
    echo "$out"
done
