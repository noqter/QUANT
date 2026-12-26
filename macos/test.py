#!/usr/bin/env python3
"""Run the QUANT Mac fixtures against an existing app, without using live inputs."""
import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "macos" / "Sources"
CLICKER = ("SystemTools", "ClickRate", "PointerClicker", "ClickerView")
SUITES = {
    "TextTests": "TextTools", "UtilityTests": "Utilities", "ColorsTests": "Colors",
    "PictureTests": "Pictures", "OnlineTests": "Online", "ScreenTests": "Screen",
    "MediaTests": "Media", "MicrophoneTests": "Mic*", "MixerTests": "Mixer",
    "PhoneTests": "Phone", "BridgeFixtures": "Bridge*", "CaptureTests": "Capture",
    "FileToolsTests": "FileTools", "SystemToolsTests": CLICKER, "ClickerFlowTests": CLICKER,
    "ClickRateTests": "ClickRate", "PaperTests": "Paper",
    "RecoveryTests": "Recovery", "PrivacyTests": "Privacy", "CatalogTests": "*",
}

DEFAULT_SUITES = tuple(SUITES)
SUITES["PhoneAudioTimingTests"] = "Bridge*"
SUITES["CameraStreamTests"] = "Bridge*"
SUITES["BridgeVideoDecoderTests"] = "Bridge*"
SUITES["CameraVideoTests"] = "Bridge*"
SUITES["MirrorEncoderTests"] = "Bridge*"
# Requires a GUI login. The fixture captures its own generated window only.
SUITES["WindowCaptureTests"] = ("Capture", "Screen")

def run(args, env, timeout=180):
    p = subprocess.run(args, cwd=ROOT, env=env, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, text=True, errors="replace", timeout=timeout)
    if p.returncode:
        raise RuntimeError(f"{Path(args[0]).name} exited with {p.returncode}\n{p.stdout[-5000:]}")
    return p.stdout

def test_one(name, env, resources, temp, snapshots, ax_flag):
    stamp = time.monotonic()
    pattern = SUITES[name]
    folder = temp / name
    folder.mkdir()
    target = folder / name
    (folder / "tools").symlink_to(resources / "tools")
    (folder / "ui").symlink_to(resources / "ui")
    (folder / "lib").symlink_to(resources / "lib")
    scratch = folder / "test files"
    scratch.mkdir()
    env = dict(env, TMPDIR=str(scratch) + "/", ORT_DISABLE_TELEMETRY="1")
    sources = temp / "Sources"
    patterns = (pattern,) if isinstance(pattern, str) else pattern
    files = {sources / "Shared.swift"}
    for glob in patterns:
        files.update(sources.glob(glob + ".swift"))
    files = sorted(files - {sources / "QuantApp.swift"})
    cmd = ["xcrun", "swiftc", "-D", ax_flag, "-swift-version", "5", "-target", "arm64-apple-macosx15.0",
           "-parse-as-library", "-j", "2"] + files + [temp / "Tests" / (name + ".swift"), "-o", target]
    if name == "CameraVideoTests":
        cmd[2:2] = ["-D", "CAMERA_VIDEO_TESTS", temp / "Tests" / "CameraStreamTests.swift"]
    if name in ("CameraStreamTests", "PhoneAudioTimingTests", "BridgeVideoDecoderTests", "CameraVideoTests", "MirrorEncoderTests"):
        cmd.insert(2, "-O")
    try:
        log = ""
        if sources / "Microphone.swift" in files:
            guard = folder / "MicEngineGuard.o"
            clang = ["xcrun", "clang", "-target", "arm64-apple-macosx15.0", "-fobjc-arc",
                     "-fobjc-exceptions", "-fobjc-arc-exceptions", "-O2"]
            log += run(clang + ["-c", sources / "MicEngineGuard.m", "-o", guard], env)
            cmd += ["-import-objc-header", sources / "MicEngineGuard.h", guard]
            if name == "MicrophoneTests":
                probe = folder / "MicEngineGuardTests"
                log += run(clang + ["-I", sources, temp / "Tests" / "MicEngineGuardTests.m",
                                    guard, "-framework", "Foundation", "-o", probe], env)
                log += run([probe], env)
        log += run(cmd, env)
        params = []
        ffmpeg = resources / "tools" / "ffmpeg"
        if not ffmpeg.exists(): ffmpeg = shutil.which("ffmpeg")
        if name == "FileToolsTests":
            params = [scratch] + ([ffmpeg] if ffmpeg else [])
        elif name == "PictureTests": params = ["-outputDirectory", scratch]
        elif name == "MediaTests":
            params = ["--engine"]
            if (resources / "tools" / "libonnxruntime.dylib").exists(): params += ["--models"]
        elif name == "PaperTests": params = [scratch, "--ocr"]
        elif name in ["RecoveryTests", "PhoneTests", "MicrophoneTests", "ColorsTests", "CaptureTests", "ScreenTests", "WindowCaptureTests"]:
            params = [scratch]
        elif name == "CatalogTests":
            params = ["-outputDirectory", scratch]
            if snapshots: params += ["--snapshots", snapshots]
        log += run([target] + params, env)
        if name == "MediaTests": log += run([target], env)
        if name == "BridgeFixtures" and (resources / "tools" / "node").exists():
            log += run([resources / "tools" / "node", temp / "Tests" / "CameraSenderTests.cjs",
                        resources / "ui" / "mac-camera.js"], env)
            log += run([resources / "tools" / "node", temp / "Tests" / "SpeakerClientTests.cjs",
                        resources / "ui" / "mobile.html"], env)
        return dict(suite=name, passed=True, seconds=round(time.monotonic() - stamp, 2), details=log.strip()[-1800:])
    except Exception as err:
        return dict(suite=name, passed=False, seconds=round(time.monotonic() - stamp, 2), details=str(err))

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="QUANT.app built with macos/build.sh")
    parser.add_argument("--jobs", type=int, default=3)
    parser.add_argument("--json", type=Path)
    parser.add_argument("--snapshots", type=Path, help="Optional directory for offscreen panel renders")
    parser.add_argument("--only", choices=SUITES, nargs="+")
    args = parser.parse_args()
    env = os.environ.copy()
    if Path("/Applications/Xcode.app/Contents/Developer").is_dir():
        env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    ax_flag = run(["/bin/bash", "macos/ax-sdk.sh"], env).strip()
    resources = args.app.resolve() / "Contents" / "Resources"
    if not (resources / "tools" / "quant-mac-engine").is_file(): parser.error("Build QUANT.app first")
    if args.snapshots: args.snapshots.mkdir(parents=True, exist_ok=True)
    records = []
    with tempfile.TemporaryDirectory(prefix="quant-fixtures-") as directory:
        # All suites see the same version, even if an editor saves during compilation.
        shutil.copytree(SOURCES, Path(directory) / "Sources")
        shutil.copytree(SOURCES.parent / "Tests", Path(directory) / "Tests")
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
            jobs = [pool.submit(test_one, name, env, resources, Path(directory).resolve(),
                                args.snapshots.resolve() if args.snapshots else None, ax_flag) for name in args.only or DEFAULT_SUITES]
            for job in concurrent.futures.as_completed(jobs):
                result = job.result()
                records.append(result)
                print(("PASS" if result["passed"] else "FAIL"), result["suite"], result["seconds"], flush=True)
                if not result["passed"]: print(result["details"], flush=True)
    if args.json: args.json.write_text(json.dumps(sorted(records, key=lambda x:x["suite"]), indent=2))
    print(sum(r["passed"] for r in records), "of", len(records), "suites passed.")
    return int(any(not r["passed"] for r in records))
if __name__ == "__main__":
    sys.exit(main())
