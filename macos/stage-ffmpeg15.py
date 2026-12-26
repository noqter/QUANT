#!/usr/bin/env python3
"""Stage private arm64 macOS 15 resources from verified Homebrew Sequoia bottles.

Run /usr/bin/python3 macos/stage-ffmpeg15.py EMPTY_DIRECTORY to download the
pinned bottles from Homebrew's registry. For offline use, add --bottles DIR
containing NAME.tar.gz for every entry below. No brew installation or source
build is performed. Keep stage-ffmpeg.py next to this file.
"""

import argparse
import hashlib
import io
import json
import runpy
import shutil
import subprocess
import tarfile
import tempfile
from pathlib import Path
from types import SimpleNamespace


stage = SimpleNamespace(**runpy.run_path(str(Path(__file__).with_name("stage-ffmpeg.py"))))

# Matches the arm64_sequoia entries of Homebrew/homebrew-core at this commit.
COMMIT = "3015bc2e6edeeb422ecf2da397eb1fc2145fa876"
BOTTLES = {
    "dav1d": ("1.5.5", "Formula/d/dav1d.rb",
                  "fb6c682102acf636d05f80ce535e9dbc3963d3940051c27fb1c51dd526b4a125"),
    "ffmpeg": ("9.1_1", "Formula/f/ffmpeg.rb",
                  "ea595af930edd643ed39dc46f0f7bc216268dc3b21a3982405612e7f48ac6566"),
    "lame": ("4.1", "Formula/l/lame.rb",
                  "e8734fa6582fcb12a485d7dcbdaded755d8b010d3b4b304b7ad5c3c54ad4952e"),
    "libvmaf": ("3.2.1", "Formula/lib/libvmaf.rb",
                  "d3cf35724639ceb6d9d92ee25a7fa4953f7ff952dc4be90aa83eb006910248b4"),
    "libvpx": ("1.17.0", "Formula/lib/libvpx.rb",
                  "dd7924c0a05fa5f840f17ab9f5fac72d8672d75b2a7d44dbbf811274f70d17d6"),
    "mpg123": ("1.34.1", "Formula/m/mpg123.rb",
                  "1321f639d916fffc2475b9f08eaf8b40676032677c23e284e691de6a7fc3fd17"),
    "openssl@4": ("4.1.1", "Formula/o/openssl@4.rb",
                  "5113ce59c9aa7434c1bc3fd30e0c6d8d37454e345d1dba5fbe2d0492a88fc8b9"),
    "opus": ("1.6.1", "Formula/o/opus.rb",
                  "85d6f1e885117016478e468f92033f648d9bab05210708fe195cacefe5be8266"),
    "svt-av1": ("4.3.0", "Formula/s/svt-av1.rb",
                  "99c39895e407e8a344ceb3d4139b102cab2c35e1b380051b19b3896ad82975bc"),
    "x264": ("r3222", "Formula/x/x264.rb",
                  "a613d44ead5d3999270970f41283eadfad8001061faf063945def6b8fb5145f4"),
    "x265": ("4.4", "Formula/x/x265.rb",
                  "7268266dd001db61227e5d26196f2271398340de502672dea5867fc8b9844555"),
    "xz": ("5.8.5", "Formula/x/xz.rb",
                  "b0519a63e2489668884ccf7260a35a8357f65c72b44659ef993f424bcdd428bd"),
}


def bottle_url(name):
    package = name.replace("@", "/")
    return f"https://ghcr.io/v2/homebrew/core/{package}/blobs/sha256:{BOTTLES[name][2]}"


def read_bottle(name, local):
    if local is not None:
        payload = (local / f"{name}.tar.gz").read_bytes()
    else:
        # Anonymous public read access to Homebrew's GHCR packages.
        payload = subprocess.check_output([
            "/usr/bin/curl", "--disable", "--fail", "--silent", "--show-error",
            "--proto", "=https", "--proto-redir", "=https", "--location",
            "--retry", "2", "--max-time", "120", "-H", "Authorization: Bearer QQ==",
            bottle_url(name)
        ])
    if hashlib.sha256(payload).hexdigest() != BOTTLES[name][2]:
        raise ValueError(f"{name}: arm64_sequoia bottle SHA-256 mismatch")
    return io.BytesIO(payload)


def unpack(cellar, local):
    """Only materialize regular files. Keep dylib aliases in memory."""
    libraries, aliases = {}, {}
    for package, (version, _, _) in BOTTLES.items():
        with tarfile.open(fileobj=read_bottle(package, local), mode="r:gz") as archive:
            for item in archive:
                parts = Path(item.name).parts
                if parts[:2] != (package, version) or ".." in parts:
                    raise ValueError(f"Unexpected member in {package}: {item.name}")
                target = cellar.joinpath(*parts)
                if len(parts) == 4 and parts[2] == "lib" and target.suffix == ".dylib":
                    if target.name in libraries:
                        raise ValueError(f"Duplicate library name: {target.name}")
                    libraries[target.name] = target
                    if item.issym() and Path(item.linkname).name == item.linkname:
                        aliases[target] = target.with_name(item.linkname)
                        continue
                elif package == "ffmpeg" and parts[2:] in (("bin", "ffmpeg"), ("bin", "ffprobe")):
                    pass
                elif len(parts) != 3 or not target.name.lower().startswith(stage.NOTICE):
                    continue
                if not item.isfile():
                    raise ValueError(f"Expected regular file: {item.name}")
                target.parent.mkdir(parents=True, exist_ok=True)
                with archive.extractfile(item) as source, target.open("xb") as out:
                    shutil.copyfileobj(source, out)
    return libraries, aliases


def discover(cellar, local):
    libraries, aliases = unpack(cellar, local)
    files, imports = {}, {}

    def visit(path, tool=False):
        source = aliases.get(path, path)
        if source in files:
            return source
        files[source] = Path("tools" if tool else "lib") / path.name
        imports[source] = {}
        names = stage.install_names(source)
        for name in names if tool else names[1:]:
            if name.startswith(stage.SYSTEM):
                continue
            if not name.startswith(("@@HOMEBREW_PREFIX@@/opt/", "@@HOMEBREW_CELLAR@@/",
                                    "/opt/homebrew/")):
                raise ValueError(f"Unexpected load command in {source}: {name}")
            # Never resolve an install name against the machine's Homebrew.
            imports[source][name] = visit(libraries[Path(name).name])
        return source

    for tool in ("ffmpeg", "ffprobe"):
        visit(cellar / "ffmpeg" / BOTTLES["ffmpeg"][0] / "bin" / tool, True)
    if {src.relative_to(cellar).parts[0] for src in files} != set(BOTTLES):
        raise ValueError("Unexpected Homebrew dependency graph")
    return files, imports


def document(root, files, minimum):
    stage.document(root, files, minimum)
    folder = root / "licenses" / "FFmpeg"
    readme = folder / "README.txt"
    text = readme.read_text(encoding="utf-8")
    text = text.replace("Installed packages", "Verified Homebrew Sequoia bottles")
    text = text.replace("The installed notices", "The bottle notices")
    readme.write_text(text, encoding="utf-8")
    records = [{
        "name": name, "version": version, "platform": "arm64_sequoia",
        "url": bottle_url(name), "sha256": digest,
        "formula": f"https://github.com/Homebrew/homebrew-core/blob/{COMMIT}/{formula}"
    } for name, (version, formula, digest) in BOTTLES.items()]
    (folder / "bottles.json").write_text(json.dumps(records, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--bottles", type=Path, help="Local archive folder for offline builds")
    args = parser.parse_args()
    dest = args.destination.resolve()
    if dest.is_relative_to(stage.BREW) or (dest.exists() and any(dest.iterdir())):
        parser.error("Use an empty staging directory outside Homebrew")
    dest.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest) as scratch:
        temp = Path(scratch)
        files, imports = discover(temp / "Cellar", args.bottles)
        root = temp / "stage"
        root.mkdir()
        minimum = stage.stage_binaries(root, files, imports)
        if minimum != "15.0":
            raise ValueError(f"Unexpected deployment target: macOS {minimum}")
        root = root.rename(temp / "Relocated Resources")
        stage.test_relocation(root, temp / "test clip.mp4")
        document(root, files, minimum)
        for folder in ("tools", "lib", "licenses"):
            (root / folder).rename(dest / folder)
    print(f"Verified FFmpeg and ffprobe with {len(files) - 2} libraries "
          f"for arm64 macOS {minimum} or newer in {dest}")


if __name__ == "__main__":
    main()
