#!/bin/sh
# Stage the local Voice Split dependencies for Apple Silicon.
# Usage: macos/fetch-onnx.sh [--verify] STAGING_DIRECTORY
# --verify is offline. Set QUANT_ARCHIVES to an absolute directory to reuse
# previously downloaded archives. Add Spleeter-LICENSE.txt and
# sherpa-onnx-LICENSE.txt there for a fully offline restore.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
umask 022
ort=onnxruntime-osx-arm64-1.32.0
model=sherpa-onnx-spleeter-2stems-int8

verify_onnx() (
    cd -- "$1"
    # ditto preserves links. Hashing their current targets would accept
    # an app that breaks when its original staging directory disappears.
    special=$(find -P tools licenses ! -type d ! -type f -print)
    if [ -n "$special" ]; then
        echo "Package the actual Voice Split files. Symbolic links and special files cannot be bundled." >&2
        exit 1
    fi
    shasum -a 256 -c <<'HASHES'
5a40e7fbaad569667a25c418b3d4fe2d7e592372d20c202ef9e44f836b015928  licenses/QUANT-Voice-Split-Sources.txt
b15e40c921ec6fe997e0d88ddab9c26fb915bebbbb9496530d3f98f317d4325a  licenses/Spleeter-LICENSE.txt
2f07c72751aed99790b8a4869cf2311df85a860b22ded05fa22803587a48922c  licenses/onnxruntime-LICENSE.txt
d8696258afcf9df7827a5e01d6b6d55ee9b461b4e82020f5f48242deb9cc2270  licenses/onnxruntime-ThirdPartyNotices.txt
cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30  licenses/sherpa-onnx-LICENSE.txt
51c5a25a3dfafd74f62f403e6e0dc7881d97c0e627c703a4d9548c5677abc8fd  tools/libonnxruntime.dylib
53a96a0d1520b45b8f3cc53262e3725defb686fc3a17490932f050721f4583f1  tools/sherpa-onnx-spleeter-2stems-int8/accompaniment.int8.onnx
6e9721864c0c1a6d86eaae92de71637b2daeb3df769c9c536053b46be8dd10aa  tools/sherpa-onnx-spleeter-2stems-int8/vocals.int8.onnx
HASHES
    codesign --verify --strict tools/libonnxruntime.dylib
)

download_onnx() {
    if [ -n "${QUANT_ARCHIVES:-}" ] && [ -f "$QUANT_ARCHIVES/${2##*/}" ]; then
        cp "$QUANT_ARCHIVES/${2##*/}" "$2"
        return
    fi
    curl -q --fail --silent --show-error --location --retry 2 --connect-timeout 20 \
        --max-time 300 --proto '=https' --proto-redir '=https' --output "$2" "$1"
}

if [ "$#" = 2 ] && [ "$1" = --verify ]; then
    verify_onnx "$2"
    exit 0
fi
if [ "$#" != 1 ] || [ -z "$1" ] || [ "$1" = --verify ]; then
    echo "Usage: $0 [--verify] STAGING_DIRECTORY" >&2
    exit 2
fi
mkdir -p -- "$1"
cd -- "$1"
for folder in tools licenses "tools/$model"; do
    if [ -L "$folder" ]; then
        echo "Refusing symbolic link $folder" >&2
        exit 1
    fi
    mkdir -p "$folder"
done
stage=$(mktemp -d .quant-onnx.XXXXXXXX)
trap 'rm -r "$stage"' EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$stage/tools" "$stage/licenses"
(
    cd "$stage"
    download_onnx "https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/$ort.tgz" "$ort.tgz"
    download_onnx "https://github.com/k2-fsa/sherpa-onnx/releases/download/source-separation-models/$model.tar.bz2" "$model.tar.bz2"
    shasum -a 256 -c <<'ARCHIVES'
8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043  onnxruntime-osx-arm64-1.32.0.tgz
c5dc8edfa08cc9a6d82670fcca15cfe671e446385e1a28c9da8c1816d238ea17  sherpa-onnx-spleeter-2stems-int8.tar.bz2
ARCHIVES
    tar -xzf "$ort.tgz" "$ort/lib/libonnxruntime.dylib" "$ort/LICENSE" "$ort/ThirdPartyNotices.txt"
    mv "$ort/lib/libonnxruntime.dylib" tools/libonnxruntime.dylib
    mv "$ort/LICENSE" licenses/onnxruntime-LICENSE.txt
    mv "$ort/ThirdPartyNotices.txt" licenses/onnxruntime-ThirdPartyNotices.txt
    tar -xjf "$model.tar.bz2" -C tools "$model/vocals.int8.onnx" "$model/accompaniment.int8.onnx"
    download_onnx https://raw.githubusercontent.com/deezer/spleeter/6f2c8a2e283914faa544631430f65b793f1b1218/LICENSE licenses/Spleeter-LICENSE.txt
    download_onnx https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/901b3f01500523010071a9ffd2744cab3bd30e8c/LICENSE licenses/sherpa-onnx-LICENSE.txt
    cat > licenses/QUANT-Voice-Split-Sources.txt <<'NOTICES'
QUANT for macOS
Voice Split

Microsoft ONNX Runtime 1.32.0 for Apple Silicon

The file libonnxruntime.dylib is the original library from Microsoft's arm64
archive. The MIT license and notices for bundled components are included in
onnxruntime-LICENSE.txt and onnxruntime-ThirdPartyNotices.txt.
Release
https://github.com/microsoft/onnxruntime/releases/tag/v1.32.0
Source
https://github.com/microsoft/onnxruntime/tree/fab30a46491a40f5e4c968b80e8a59acbbb91b53
Official archive
https://github.com/microsoft/onnxruntime/releases/download/v1.32.0/onnxruntime-osx-arm64-1.32.0.tgz
SHA-256  8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043
Privacy settings
https://github.com/microsoft/onnxruntime/blob/v1.32.0/docs/Privacy.md#disabling-telemetry

Spleeter by Deezer

Voice Split uses the two-stem model converted to ONNX and quantized to
8-bit integers by the sherpa-onnx project. The upstream models separate
vocals and accompaniment. In three-track mode QUANT further splits the
accompaniment with a harmonic and percussive filter.

See Spleeter-LICENSE.txt for Deezer's MIT notice and sherpa-onnx-LICENSE.txt
for the Apache License 2.0 of the conversion project.
Original project and paper
https://github.com/deezer/spleeter
https://github.com/deezer/spleeter/blob/6f2c8a2e283914faa544631430f65b793f1b1218/paper.md
https://doi.org/10.21105/joss.02154
Conversion and release
https://k2-fsa.github.io/sherpa/onnx/source-separation/models.html
https://github.com/k2-fsa/sherpa-onnx/releases/tag/source-separation-models

Archive and SHA-256 values pinned in QUANT's src/split.rs
https://github.com/k2-fsa/sherpa-onnx/releases/download/source-separation-models/sherpa-onnx-spleeter-2stems-int8.tar.bz2
SHA-256  c5dc8edfa08cc9a6d82670fcca15cfe671e446385e1a28c9da8c1816d238ea17
vocals.int8.onnx
SHA-256  6e9721864c0c1a6d86eaae92de71637b2daeb3df769c9c536053b46be8dd10aa
accompaniment.int8.onnx
SHA-256  53a96a0d1520b45b8f3cc53262e3725defb686fc3a17490932f050721f4583f1
NOTICES
)
verify_onnx "$stage"
for src in "$stage"/tools/*.dylib "$stage"/tools/"$model"/*.onnx "$stage"/licenses/*; do
    dest=${src#*/}
    if [ -L "$dest" ] || { [ -e "$dest" ] && ! cmp -s "$src" "$dest"; }; then
        echo "Refusing to overwrite $dest. Choose a fresh staging directory." >&2
        exit 1
    fi
done
for src in "$stage"/tools/*.dylib "$stage"/tools/"$model"/*.onnx "$stage"/licenses/*; do
    dest=${src#*/}
    if [ ! -e "$dest" ]; then mv "$src" "$dest"; fi
done
verify_onnx .
