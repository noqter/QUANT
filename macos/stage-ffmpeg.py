#!/usr/bin/env python3
"""Prepare local FFmpeg resources for a private Apple Silicon build of QUANT.

Usage: /usr/bin/python3 macos/stage-ffmpeg.py EMPTY_DIRECTORY
Keep tools/, lib/ and licenses/ together when copying to Contents/Resources.
This script never installs packages, downloads files or edits the Homebrew keg.
"""

import argparse
import json
import re
import shutil
import subprocess
import tempfile
from pathlib import Path


BREW = Path("/opt/homebrew")
CELLAR = (BREW / "Cellar").resolve()
SYSTEM = ("/System/Library/", "/usr/lib/")
NOTICE = ("license", "licence", "copying", "copyright", "authors", "notice", "patent")
ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}


def run(*args, trace=False):
    env = dict(ENV, DYLD_PRINT_LIBRARIES="1") if trace else ENV
    result = subprocess.run(args, capture_output=True, text=True, env=env)
    if result.returncode:
        raise RuntimeError(f"{args[0]} failed ({result.returncode}): {result.stderr}")
    if trace and str(BREW) in result.stderr:
        raise RuntimeError(f"{args[0]} still loads Homebrew libraries")
    return result.stdout


def install_names(binary):
    lines = run("otool", "-arch", "arm64", "-L", binary).splitlines()
    return [line.strip().split(" (compatibility version")[0] for line in lines[1:]]


def discover():
    """Map resolved source paths to destination paths and their original imports."""
    files = {}
    imports = {}

    def visit(path, is_tool=False):
        source = path.resolve(strict=True)
        if source in files:
            return source
        if not source.is_relative_to(CELLAR) or not source.is_file():
            raise ValueError(f"Expected a local Homebrew file, got {source}")
        relative = Path("tools" if is_tool else "lib") / path.name
        if relative in files.values():
            raise ValueError(f"Two Homebrew libraries map to {relative}")
        files[source] = relative
        imports[source] = {}
        names = install_names(source)
        # A dylib's first otool -L entry is its own LC_ID_DYLIB.
        for name in names if is_tool else names[1:]:
            if name.startswith(SYSTEM):
                continue
            if not name.startswith("/") or not name.endswith(".dylib"):
                raise ValueError(f"Unsupported Homebrew dependency in {source}: {name}")
            imports[source][name] = visit(Path(name))
        return source

    for tool in ("ffmpeg", "ffprobe"):
        visit(BREW / "bin" / tool, True)
    if sum(f.stat().st_size for f in files) > 250_000_000:
        raise ValueError("FFmpeg and its dependencies exceed 250 MB")
    return files, imports


def stage_binaries(root, files, imports):
    versions = []
    for source, relative in files.items():
        target = root / relative
        target.parent.mkdir(exist_ok=True)
        shutil.copyfile(source, target)
        target.chmod(0o755)
        library = relative.parent.name == "lib"
        prefix = "@loader_path/" if library else "@executable_path/../lib/"
        options = ["-id", prefix + target.name] if library else []
        for name, dependency in imports[source].items():
            options.extend(["-change", name, prefix + files[dependency].name])
        if options:
            run("install_name_tool", *options, target)
        run("codesign", "--force", "--sign", "-", "--timestamp=none", target)
        run("codesign", "--verify", "--strict", target)
        for name in install_names(target):
            if not name.startswith(SYSTEM) and name != prefix + Path(name).name:
                raise ValueError(f"Non-relocatable install name in {target}: {name}")
        commands = run("otool", "-arch", "arm64", "-l", target)
        if re.search(r"^\s*path /", commands, re.MULTILINE):
            raise ValueError(f"Unexpected absolute run path in {target}")
        version = re.search(r"^\s*minos ([0-9.]+)", commands, re.MULTILINE)
        if version is None:
            raise ValueError(f"Cannot determine minimum macOS for {target}")
        versions.append(version.group(1))
    return max(versions, key=lambda version: tuple(map(int, version.split("."))))


def document(root, files, minimum):
    dest = root / "licenses" / "FFmpeg"
    dest.mkdir(parents=True)
    (dest / "minimum-macos.txt").write_text(minimum + "\n")
    description = [
        "QUANT local build for Apple Silicon", f"Minimum macOS for FFmpeg: {minimum}",
        "Private local use. This package was not prepared for redistribution.",
        "The binaries below are Homebrew copies with relative Mach-O install names",
        "and ad hoc signatures. The installed notices are included alongside this",
        "file. Corresponding source code for these third-party binaries is absent.",
        "", "Installed packages and staged files"
    ]
    for keg in sorted({source.parent.parent for source in files}):
        package = f"{keg.parent.name}-{keg.name}"
        names = sorted(str(files[f]) for f in files if f.parent.parent == keg)
        description.append(f"{package}: {', '.join(names)}")
        folder = dest / package
        folder.mkdir()
        for item in sorted(keg.iterdir()):
            if item.name.lower().startswith(NOTICE) and item.is_file():
                shutil.copyfile(item, folder / item.name)
        if not any(folder.iterdir()):
            raise ValueError(f"No installed license notices found for {package}")
    ffmpeg = root / "tools" / "ffmpeg"
    description.extend(["", run(ffmpeg, "-version"), run(ffmpeg, "-hide_banner", "-L")])
    (dest / "README.txt").write_text("\n".join(description), encoding="utf-8")
    for report in ("codecs", "encoders", "decoders", "filters"):
        listing = run(ffmpeg, "-hide_banner", "-" + report)
        (dest / (report + ".txt")).write_text(listing, encoding="utf-8")


def test_relocation(root, sample):
    ffmpeg = root / "tools" / "ffmpeg"
    ffprobe = root / "tools" / "ffprobe"
    run(ffmpeg, "-nostdin", "-v", "error", "-f", "lavfi", "-i",
        "color=black:s=160x90:r=10:d=0.3", "-f", "lavfi", "-i",
        "anullsrc=r=48000:cl=stereo:d=0.3", "-c:v", "libx264", "-preset",
        "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", sample, trace=True)
    info = run(ffprobe, "-v", "error", "-show_entries", "stream=codec_name",
               "-of", "json", sample, trace=True)
    if {s["codec_name"] for s in json.loads(info)["streams"]} != {"h264", "aac"}:
        raise ValueError(f"Unexpected media streams after relocation: {info}")
    run(ffmpeg, "-nostdin", "-xerror", "-v", "error", "-i", sample, "-f",
        "null", "-", trace=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="New or empty staging folder")
    dest = parser.parse_args().destination.resolve()
    if dest.is_relative_to(BREW) or (dest.exists() and any(dest.iterdir())):
        parser.error("Use an empty staging directory outside Homebrew")
    files, imports = discover()
    dest.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest) as scratch:
        root = Path(scratch) / "stage"
        root.mkdir()
        minimum = stage_binaries(root, files, imports)
        root = root.rename(Path(scratch) / "Relocated Resources")
        test_relocation(root, Path(scratch) / "test clip.mp4")
        document(root, files, minimum)
        for folder in ("tools", "lib", "licenses"):
            (root / folder).rename(dest / folder)
    print(f"Verified FFmpeg and ffprobe with {len(files) - 2} libraries "
          f"for macOS {minimum} or newer in {dest}")


if __name__ == "__main__":
    main()
