#!/usr/bin/env bash
# Builds dist/QUANT-<version>-x86_64.AppImage.
#
# Needs linuxdeploy (https://github.com/linuxdeploy/linuxdeploy) on PATH or in
# $LINUXDEPLOY. Build on the oldest distribution you want to support: the
# AppImage needs at least the glibc version of the build machine.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"
linuxdeploy=${LINUXDEPLOY:-linuxdeploy}
command -v "$linuxdeploy" >/dev/null || {
    echo "linuxdeploy not found; put it on PATH or set LINUXDEPLOY" >&2
    exit 1
}
version=$(sed -n 's/^version *= *"\(.*\)"/\1/p' Cargo.toml | head -n 1)
target=${CARGO_TARGET_DIR:-target}

cargo build --locked --release --bin quant-linux

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="$work/AppDir"
install -Dm644 LICENSE "$app/usr/share/licenses/quant/LICENSE"
install -Dm644 THIRD_PARTY.md "$app/usr/share/licenses/quant/THIRD_PARTY.md"
install -Dm644 ui/mark.png "$work/quant-linux.png"

mkdir -p dist
out="$root/dist/QUANT-$version-x86_64.AppImage"
LDAI_OUTPUT="$out" ARCH=x86_64 "$linuxdeploy" \
    --appdir "$app" \
    --executable "$target/release/quant-linux" \
    --desktop-file packaging/linux/quant-linux.desktop \
    --icon-file "$work/quant-linux.png" \
    --output appimage
echo "$out"
