#!/bin/sh
# Stage pinned official binaries and notices for a local macOS build.
# Usage: macos/fetch-tools.sh [--verify] STAGING_DIRECTORY
# Verification works offline. No downloaded program is executed. You can set
# QUANT_ARCHIVES to an absolute directory of files under their upstream names.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
umask 022

verify_helpers() (
    cd -- "$1"
    # ditto preserves links. Hashing their current targets would accept
    # an app that breaks when its original staging directory disappears.
    special=$(find -P tools licenses ! -type d ! -type f -print)
    if [ -n "$special" ]; then
        echo "Package the actual helper files. Symbolic links and special files cannot be bundled." >&2
        exit 1
    fi
    shasum -a 256 -c <<'HASHES'
7bc30ef77e903a8c55b5a37593066215598f18069d0f054d4b90db5011749470  tools/node
1f5896e8d8f6a29c97ce1b9831923284cbe852d086a52b9d7286065e5bbed619  tools/yt-dlp
1566d3e45ef9276ddbf693d9eb7e4fa60d25261c13f9feebb800158294d88cc8  licenses/node-LICENSE.txt
3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986  licenses/yt-dlp-GPL-3.0.txt
7e12e5df4bae12cb21581ba157ced20e1986a0508dd10d0e8a4ab9a4cf94e85c  licenses/yt-dlp-LICENSE.txt
510233b06ab5222b087d3384ac82ee3f369fde9991fb71e08175d88b72383584  licenses/yt-dlp-THIRD_PARTY_LICENSES.txt
9ec158926fd5b7c15545aebda2c3417ad299ad249ec7c588bedcb881cdf0e450  licenses/QUANT-Helper-Sources.txt
HASHES
    for helper in tools/node tools/yt-dlp; do
        if [ ! -x "$helper" ]; then
            echo "$helper must be executable." >&2
            exit 1
        fi
    done
    codesign --verify --strict --all-architectures -R='anchor apple generic and certificate leaf[subject.OU] = "HX7739G8FX" and identifier "node"' tools/node
    codesign --verify --strict --all-architectures tools/yt-dlp
)

download_helper() {
    if [ -n "${QUANT_ARCHIVES:-}" ] && [ -f "$QUANT_ARCHIVES/${1##*/}" ]; then
        cp "$QUANT_ARCHIVES/${1##*/}" "$2"
        return
    fi
    curl -q --fail --silent --show-error --location --retry 2 --connect-timeout 20 \
        --max-time 300 --proto '=https' --proto-redir '=https' --output "$2" "$1"
}

if [ "$#" = 2 ] && [ "$1" = --verify ]; then
    verify_helpers "$2"
    exit 0
fi
if [ "$#" != 1 ] || [ -z "$1" ] || [ "$1" = --verify ]; then
    echo "Usage: $0 [--verify] STAGING_DIRECTORY" >&2
    exit 2
fi
mkdir -p -- "$1"
cd -- "$1"
for folder in tools licenses; do
    if [ -L "$folder" ]; then
        echo "Refusing symbolic link $folder" >&2
        exit 1
    fi
    mkdir -p "$folder"
done
stage=$(mktemp -d .quant-tools.XXXXXXXX)
trap 'rm -r "$stage"' EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$stage/tools" "$stage/licenses"
(
    cd "$stage"
    node=node-v26.15.1-darwin-arm64
    download_helper "https://nodejs.org/dist/v26.15.1/$node.tar.xz" "$node.tar.xz"
    echo "6c0bb15defe2f5ce840456c1fbb47a9e53a5783ae6a6da0014b73bb81f0d2d20  $node.tar.xz" | shasum -a 256 -c
    tar -xJf "$node.tar.xz" "$node/bin/node" "$node/LICENSE"
    mv "$node/bin/node" tools/node
    mv "$node/LICENSE" licenses/node-LICENSE.txt

    base=https://raw.githubusercontent.com/yt-dlp/yt-dlp/2026.12.12
    download_helper https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp_macos tools/yt-dlp
    download_helper "$base/LICENSE" licenses/yt-dlp-LICENSE.txt
    download_helper "$base/THIRD_PARTY_LICENSES.txt" licenses/yt-dlp-THIRD_PARTY_LICENSES.txt
    download_helper https://www.gnu.org/licenses/gpl-3.0.txt licenses/yt-dlp-GPL-3.0.txt
    chmod 755 tools/node tools/yt-dlp
    cat > licenses/QUANT-Helper-Sources.txt <<'NOTICES'
QUANT for macOS
Additional command-line helpers

QUANT invokes the following unmodified upstream programs as separate processes.
The programs and their bundled dependencies retain their own licenses.

Node.js v26.15.1 LTS for Apple Silicon

The file named node is bin/node from the official darwin-arm64 archive.
The MIT license and bundled component notices are in node-LICENSE.txt.
Release and SHA-256 checksums
https://nodejs.org/en/blog/release/v26.15.1
https://nodejs.org/dist/v26.15.1/SHASUMS256.txt
Binary archive
https://nodejs.org/dist/v26.15.1/node-v26.15.1-darwin-arm64.tar.xz
SHA-256  6c0bb15defe2f5ce840456c1fbb47a9e53a5783ae6a6da0014b73bb81f0d2d20
Source
https://nodejs.org/dist/v26.15.1/node-v26.15.1.tar.xz

yt-dlp 2026.12.12 for macOS

The file named yt-dlp is the universal yt-dlp_macos executable. The combined
PyInstaller build is available under GPL version 3 or later. See
yt-dlp-GPL-3.0.txt for its terms. The core project's Unlicense appears in
yt-dlp-LICENSE.txt. The additional notices and upstream source locations
for bundled components appear in yt-dlp-THIRD_PARTY_LICENSES.txt.
Release and SHA-256 checksums
https://github.com/yt-dlp/yt-dlp/releases/tag/2026.12.12
https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/SHA2-256SUMS
Executable
https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp_macos
SHA-256  1f5896e8d8f6a29c97ce1b9831923284cbe852d086a52b9d7286065e5bbed619
Source and build instructions
https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp.tar.gz
https://github.com/yt-dlp/yt-dlp/tree/2026.12.12#compiling
https://github.com/yt-dlp/yt-dlp/blob/2026.12.12/THIRD_PARTY_LICENSES.txt
NOTICES
)
verify_helpers "$stage"
for src in "$stage"/tools/* "$stage"/licenses/*; do
    dest=${src#*/}
    if [ -L "$dest" ] || { [ -e "$dest" ] && ! cmp -s "$src" "$dest"; }; then
        echo "Refusing to overwrite $dest. Choose a fresh staging directory." >&2
        exit 1
    fi
done
for src in "$stage"/tools/* "$stage"/licenses/*; do
    dest=${src#*/}
    if [ ! -e "$dest" ]; then mv "$src" "$dest"; fi
done
verify_helpers .
