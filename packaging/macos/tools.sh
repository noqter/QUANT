#!/bin/sh
# Fetches the pinned runtime files into tools/. A file without a hash in packaging/macos/tools.sha256 is refused:
# take the SHA-256 from the release page of its project and put it there first.
# FFmpeg publishes no macOS binaries. Build it and put ffmpeg and ffprobe into tools/ yourself
# (static, so they run on another Mac), or leave them out and the app uses Homebrew's.
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
case $(uname -m) in
    arm64) node_arch=arm64 ort_arch=arm64 ;;
    x86_64) node_arch=x64 ort_arch=x86_64 ;;
    *) echo "unsupported machine" >&2; exit 1 ;;
esac
node=node-v24.11.0-darwin-$node_arch
ort=onnxruntime-osx-$ort_arch-1.22.0
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

fetch() { # file url
    hash=$(awk -v name="$1" '$2 == name { print $1 }' "$root/packaging/macos/tools.sha256")
    if [ "${#hash}" != 64 ]; then
        echo "refused: tools.sha256 has no hash for $1" >&2
        return 1
    fi
    curl --fail --silent --show-error --location --proto '=https' -o "$stage/$1" "$2"
    echo "$hash  $stage/$1" | shasum -a 256 -c - >/dev/null
}

failed=
if fetch "$node.tar.gz" "https://nodejs.org/dist/v24.11.0/$node.tar.gz"; then
    tar -xzf "$stage/$node.tar.gz" -C "$stage"
    cp "$stage/$node/bin/node" "$root/tools/node"
else failed=1; fi
if fetch yt-dlp_macos "https://github.com/yt-dlp/yt-dlp/releases/download/2025.09.26/yt-dlp_macos"; then
    cp "$stage/yt-dlp_macos" "$root/tools/yt-dlp"
    chmod +x "$root/tools/yt-dlp"
else failed=1; fi
if fetch "$ort.tgz" "https://github.com/microsoft/onnxruntime/releases/download/v1.22.0/$ort.tgz"; then
    tar -xzf "$stage/$ort.tgz" -C "$stage"
    cp -L "$stage/$ort/lib/libonnxruntime.dylib" "$root/tools/libonnxruntime.dylib"
else failed=1; fi
[ -z "$failed" ] || { echo "some files were not fetched" >&2; exit 1; }
