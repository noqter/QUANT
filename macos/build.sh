#!/bin/bash
# Build the independent macOS front end plus the shared QUANT Rust helper.
# Optional QUANT_HELPERS, QUANT_ONNX and QUANT_FFMPEG point to prepared staging folders.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo 'Build this target on an Apple silicon Mac.' >&2
    exit 1
fi
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
out="${1:-$PWD/dist/macos}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
stage="$(mktemp -d "$out/.quant.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/QUANT.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources/"{ui,tools,licenses} "$stage/QUANT.iconset"
cp macos/Info.plist "$app/Contents/"
plutil -lint "$app/Contents/Info.plist"
cp ui/{en.json,icons.json,mark.png,mobile.html,bridge.cjs,mac-camera.js,mac-mirror.js} "$resources/ui/"
cp LICENSE THIRD_PARTY.md "$resources/licenses/"
cp tools/*-LICENSE.txt "$resources/licenses/"
for stagevar in QUANT_HELPERS QUANT_ONNX QUANT_FFMPEG; do
    source_path="${!stagevar:-}"
    [[ -z "$source_path" ]] && continue
    case "$stagevar" in
        QUANT_HELPERS) macos/fetch-tools.sh --verify "$source_path" ;;
        QUANT_ONNX) macos/fetch-onnx.sh --verify "$source_path" ;;
        QUANT_FFMPEG)
            [[ -x "$source_path/tools/ffmpeg" && -x "$source_path/tools/ffprobe" ]]
            if [[ "$(cut -d. -f1 "$source_path/licenses/FFmpeg/minimum-macos.txt")" == 27 ]]; then
                touch "$resources/tools/ffmpeg.macos27"
            fi
            ditto "$source_path/lib" "$resources/lib"
            ;;
    esac
    ditto "$source_path/tools" "$resources/tools"
    ditto "$source_path/licenses" "$resources/licenses"
done
cp -R macos/Sources "$stage/Sources"
xcrun swift macos/Icon.swift icon.ico "$stage/QUANT.iconset"
iconutil -c icns "$stage/QUANT.iconset" -o "$resources/QUANT.icns"
# Keep local usernames and checkout locations out of Rust panic strings.
# Respect custom compiler flags. Encoded flags preserve spaces in paths.
if [[ -z "${CARGO_ENCODED_RUSTFLAGS:-}" && -z "${RUSTFLAGS:-}" ]]; then
    flags="--remap-path-prefix=$PWD=/quant"
    cargo_home="${CARGO_HOME:-$HOME/.cargo}"
    if [[ -d "$cargo_home" ]]; then
        flags+=$'\x1f'"--remap-path-prefix=$(cd "$cargo_home" && pwd -P)=/cargo"
    fi
    export CARGO_ENCODED_RUSTFLAGS="$flags"
fi
cargo build --locked --release --bin quant-mac-engine
cp "${CARGO_TARGET_DIR:-target}/release/quant-mac-engine" "$resources/tools/"
codesign --force --sign - --timestamp=none "$resources/tools/quant-mac-engine"
xcrun clang -target arm64-apple-macosx15.0 -fobjc-arc -fobjc-exceptions -fobjc-arc-exceptions \
    -O2 -c "$stage/Sources/MicEngineGuard.m" -o "$stage/MicEngineGuard.o"
# The developer may use a newer compiler with a previous SDK.
ax_flag="$(bash macos/ax-sdk.sh)"
xcrun swiftc -D "$ax_flag" -swift-version 5 -target arm64-apple-macosx15.0 -parse-as-library \
    -import-objc-header "$stage/Sources/MicEngineGuard.h" "$stage/MicEngineGuard.o" \
    -module-name QUANT -j "${SWIFT_JOBS:-6}" "${SWIFT_OPT:--O}" \
    "$stage"/Sources/*.swift -o "$app/Contents/MacOS/QUANT"
# Local builds use an ad hoc signature unless a developer explicitly selects
# their own identity. Never choose a key automatically or fall back on failure.
codesign --force --sign "${QUANT_SIGN_IDENTITY:--}" --timestamp=none "$app"
codesign --verify --strict --deep "$app"
"$app/Contents/MacOS/QUANT" --check-package
if [[ -e "$out/QUANT.app" ]]; then
    previous="$out/QUANT.app/Contents/Info.plist"
    if [[ ! -f "$previous" || "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$previous")" != org.quant-community.mac.alpha ]]; then
        echo "Refusing to replace unrelated app at $out/QUANT.app" >&2
        exit 1
    fi
    mv "$out/QUANT.app" "$stage/previous.app"
fi
if ! mv "$app" "$out/QUANT.app"; then
    [[ ! -d "$stage/previous.app" ]] || mv "$stage/previous.app" "$out/QUANT.app"
    exit 1
fi
echo "Ready: $out/QUANT.app"
