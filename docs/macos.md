# QUANT for macOS · native alpha

This experimental SwiftUI front end targets Apple silicon on macOS 15 or newer. It is an independent port of [QUANT 1.24.1](https://github.com/noqter/QUANT/tree/4d9a823c13bc51b5db1326f2fc35e24f56b58af8). It shares the English catalog, icons, Rust processing engine and mobile web resources with the upstream project. The 103 active catalog entries open into 17 families of panels. The scope of some tools differs from Windows.

![Native QUANT tool browser in the classic dark appearance](macos-tools.png)

## Build

Use an Apple silicon Mac, a full installation of Xcode with the macOS 26 SDK or later, a recent stable Rust toolchain supporting edition 2024, and Python 3.9 or later for tests. The development build used Xcode 27.3 and Rust 1.101.0. Start at the root of this source tree. No project generator is required.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cargo check --locked --all-targets
macos/build.sh
dist/macos/QUANT.app/Contents/MacOS/QUANT --check-package
open dist/macos/QUANT.app
```

The build produces an ad hoc signed local app. If you have an Apple Development signing identity, you can explicitly set `QUANT_SIGN_IDENTITY` to its signing name or fingerprint when building locally. Using a consistent identity can help macOS recognize subsequent builds. The script never selects a personal certificate automatically. See [Apple's notes on code signing requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements). Use `--list-tools` to print the catalog, panel IDs and selected platform notes. A plain Cargo build creates the command-line helper. The graphical front end needs `macos/build.sh`.

### Optional tools

A minimal build can find command-line tools installed in standard Homebrew directories. FFmpeg and ffprobe handle media. Node.js is needed for phone pairing in the camera, microphone, remote touchpad, mirror and speaker panels. Online media also uses yt-dlp. Voice Split can use ONNX Runtime and the local Spleeter models. Settings shows the runtime tools found on this Mac.

To reproduce the expanded local build, use fresh staging directories. These commands download pinned public packages and check their digests. The FFmpeg script relocates its libraries and verifies the result. None of these commands installs software system-wide.

```sh
export QUANT_HELPERS="$PWD/dist/stage/helpers"
export QUANT_ONNX="$PWD/dist/stage/onnx"
export QUANT_FFMPEG="$PWD/dist/stage/ffmpeg"
macos/fetch-tools.sh "$QUANT_HELPERS"
macos/fetch-onnx.sh "$QUANT_ONNX"
/usr/bin/python3 macos/stage-ffmpeg15.py "$QUANT_FFMPEG"
macos/build.sh
macos/dmg.sh
```

`macos/dmg.sh` creates a verified local disk image, refusing to replace an existing image. It accepts a bundle path and a new destination path. The app is unnotarized. For public binaries, review signing, notarization, model terms and each dependency's redistribution and source requirements first. License notices and package provenance are under `Contents/Resources/licenses`. This source tree contains build scripts, with no staged third-party binaries.

## Usage

- **⌘K** focuses search. A few common German search terms are included. Return opens the first result.
- **⌘1–4** open Tools, Favorites, Recent and Library. **⌘D** toggles the current favorite. **⌘[** goes back. **⇧⌘L** switches between the narrow launcher and the grid. Opening a tool expands the window.
- **⌘,** opens Settings. Choose System, Light or Dark. Enable **Liquid Glass** for the sidebar, navigation and search. macOS 26 or newer uses [SwiftUI Liquid Glass](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views), a window material that picks up the desktop and a native category picker. Earlier systems use frosted material. Reduce Transparency takes priority. The classic layout is the default. You can also switch styles from the Navigate menu without leaving the current tool.
- Exports default to `~/Movies/QUANT`. Change the folder in Settings. **⇧⌘O** opens it in Finder. Library lists up to 500 recent files and offers Quick Look on supported formats.
- **⌃⌥⌘S** saves a clip or finishes a recording while capture is active. Closing the panel stops capture. Leaving Clipping discards any unsaved history.

## Scope and permissions

| Area | Behavior in this build |
| --- | --- |
| Recording and clips | Select a display or window with the macOS picker. Audio can be off, system only, microphone only or both. Clips start at a keyframe within the selected 5–60 second history and can be up to one second shorter. Finalizing long static sections can temporarily require space for another copy of the recording. No background capture starts at launch. |
| Images and OCR | Vision provides foreground isolation and text recognition. Image exports are 8-bit sRGB and work with the first frame. Apple Translation may need a language pack. |
| Documents | PDFKit, Vision and native text import cover PDFs, scans and basic Word layouts. Complex formatting, spreadsheets and presentations need LibreOffice. |
| Voice and mixing | Voice Changer uses the real-time AUPitch effect on microphone input. File exports use a separate time-pitch converter. Monitor volume has no effect on the recorded 48 kHz mono WAV. Optional AI processing is opt-in per file and uses a separately running w-okada service on 127.0.0.1. The application mixer uses the default stereo output. |
| Phone transfers | File and clipboard tools use short-lived HTTP links on private IPv4 networks. Traffic is unencrypted. Use a trusted network. Clipboard transfer is manual. |
| Phone audio, video, input and mirroring | Check the pairing code before approving. The temporary HTTPS certificate can prevent some browsers from accessing camera or microphone. Mirroring shows the selected display, including notifications. Using the phone in another app may require OBS or a separately installed loopback audio device. |
| Display and privacy | Display colour can temporarily apply a curve on a compatible display. The tool backs up the current values, verifies the write and reverts after 15 seconds unless you choose Keep. Restore or leaving the tool reverts a kept adjustment. Existing ICC profiles stay in place. Privacy Cover is visible locally, and a separately shared window can bypass it. Verify the receiving view before relying on the cover. |
| Files | App Inspector can move a confirmed closed third-party application to the Trash. Related files stay in place. Restore files opens the Trash in Finder for Put Back. For backups, choose or drop the files into the upper area. Choose or drop a destination folder onto Copy to. The default is Downloads. Only the Copy button writes files, and existing names are preserved. Auto Sorter previews moves and stores undo information. |
| Networking and input | Download Limiter controls a direct download started in that panel. The separate speed test transfers real data. Auto clicker repeats left clicks or a sequence of accessible button presses. Online tools depend on third-party site availability. |

macOS may request Screen & System Audio Recording, microphone, Accessibility, local network or folder access when the corresponding action is used. Grant only the access needed. Rebuilding an ad hoc signed application can trigger new permission requests.

## Input and display controls

**Remote Touchpad** lets you create and scan a QR code before granting input access. Choose a trusted local network and **Create pairing QR code**. On your phone, check the temporary certificate and compare the six digits with the Mac. The Mac must have permission to send pointer events before you can approve control. Granting access alone never approves a phone. Typing starts off. Secure input and held modifiers can pause control. Revoking permission ends an authorized session.

If control stays locked, use **Check again**. From macOS 27.3, review [System & App Protection Override](https://support.apple.com/149699) in Privacy & Security. Earlier versions use Accessibility. Access to an individual app can be sufficient for advanced button sequences while system-wide pointer events remain unavailable. **Request access…** asks macOS for the relevant permission. Only allow control by an app you trust. Full Disk Access is unnecessary. Check the build number and **Show in Finder** under the access controls. If a locally rebuilt app looks enabled but is still denied, expand **Already enabled in Settings?** for instructions to reselect that copy. On a pending request, **Set up pointer access…** asks for system access only. Compare the code again before approving the phone. The optional **Test pointer** check in the unpaired view moves the pointer 12 points and back without clicking. Keep the mouse still while testing. Quit prior copies and reopen the correct one if needed. The phone request expires after three minutes or when QUANT quits.

**Auto clicker** repeats left clicks at a rate of 1–30 per second or 1–1,800 per minute. Choose **Stop after** for a fixed number of clicks. Press **Start** and move the pointer over a safe target in another app within three seconds. Hold Control, move away from the target or press **Stop** to end the run. The first click may activate the other window. The counter reports events sent, which an app may ignore.

**Advanced button sequences** offers a practice counter under **Try a demo**. For a sequence, use **App buttons**, select an open app and choose **Pick button**. Hover over the button until the countdown ends. Review the sequence before starting. This mode supports up to six labelled push buttons in one standard window and 30 total presses.

**Display colour** starts in preview mode. Move a slider or load a preset, then choose **Apply to display**. The saved preset contains slider values only. Keep the tool open for the duration of a confirmed adjustment. If the driver rejects an adjustment or the display is mirrored, use the preview and macOS Displays settings. A new external change to the profile or colour curves takes precedence over a stale backup.

## Checking Voice Changer

The microphone graph cannot contain a format converter such as AVAudioUnitTimePitch, including when bypassed. The live path uses a fixed-rate pitch effect. MicrophoneTests checks the graph, writes a synthetic WAV from a manual input node, exercises pitch changes through zero and verifies that muting the monitor preserves the recorded signal. The build also compiles a small Objective-C wrapper for synchronous exceptions raised by AVFAudio at live startup. A fake engine exercises that failure path.

To check a physical input, open **Voice Changer**, leave **Monitor** off, select the input, then choose **Test input**. The meter should respond to speech. Use **Stop input** to finish without recording. Choosing **Record WAV** instead writes the processed voice to the configured output folder until **Stop & save**. Check **Natural**, **Deep** and **Tiny** while recording and compare the saved audio. Use headphones for monitoring.

## Checking a phone connection

For **Wi-Fi Speaker**, check **Recording access available** on the Mac. The ScreenCaptureKit source requires the top **Screen & System Audio Recording** section in Privacy & Security. Only audio leaves the Mac. Use **Request recording access…** before pairing or **Set up recording access…** while comparing codes. If macOS requests a restart, reopen the same app and generate a new QR code. Pair the phone, allow audio sharing and tap **Play** in the browser. Play a source outside QUANT. Inspect **Mac audio** and **Phone playback** separately. If the browser reports playback but there is no sound, try **Test phone sound** on the phone first. Check media volume and Bluetooth or AirPlay routing. With playback running, use **Send test tone** on the Mac to test the connection without relying on system capture data. This briefly replaces stream audio with a generated tone. Stop on the Mac to end sharing. The phone sends only a bounded status, peak, buffer length and sequence number back to this session. A running browser clock cannot confirm audible output.

Open **Virtual Camera** (search for `wificam` or `Handykamera`). Pair on the same trusted network, compare the code, allow the connection on the Mac and tap **Start** on the phone. Keep its browser tab visible. The Mac shows the codec, the number of frames received and the rate at which the preview layer updates. **10s motion test** shows a moving dot and measures the average preview rate and longest gap over ten seconds. It keeps counters in memory and saves no video.

The camera prefers low-latency H.264 when WebCodecs and the native decoder are available. The OBS Browser source still serves JPEG over loopback. When the browser or encoder cannot deliver H.264, the app switches to JPEG and shows the reason under the preview. Only a predefined reason code is sent over the paired connection. **Auto** starts at up to 960 × 540 for 16:9 video and can reduce JPEG size on a slow link. A fixed size can trade frame rate for detail. Screen mirroring also negotiates H.264 and falls back to JPEG. Both directions target up to 30 fps. A slower camera, power-saving mode, an occluded window and network contention can all lower that rate.

## Verification

```sh
app=dist/macos/QUANT.app
codesign --verify --strict --deep "$app"
"$app/Contents/MacOS/QUANT" --check-package
cargo test --locked --release --bin quant-mac-engine
cargo test --locked --release --test mac_engine cli_
/usr/bin/python3 macos/test.py "$app" --jobs 3 --json dist/macos/test-results.json
```

The 20 default fixture suites use the expanded bundle. For a minimal build, use the selection in [the macOS workflow](../.github/workflows/macos.yml). To run a particular suite, add `--only CatalogTests` or `--only MediaTests`. The catalog suite opens all 103 active panels offscreen and checks search by name and ID, artwork, output handling, compact mode, appearance and subprocess shutdown. Optional `--snapshots DIRECTORY` writes local QA images. Inspect them for local paths and network addresses before sharing.

For additional real-time checks with generated material, run the following suites serially on an idle Apple silicon Mac. These tests use the bundled tools and local HTTPS. They verify frame IDs, ordering, recovery, preview layer updates, OBS data and audio timing. The measurements exclude the physical camera, Wi-Fi and panel scanout.

```sh
/usr/bin/python3 macos/test.py "$app" --jobs 1 --only CameraStreamTests CameraVideoTests BridgeVideoDecoderTests MirrorEncoderTests PhoneAudioTimingTests
```

The three Rust CLI integration tests above run without FFmpeg. With FFmpeg and ffprobe available to the engine, omit `cli_` to run all seven integration tests. To exercise ScreenCaptureKit and Vision in a logged-in GUI session, run `/usr/bin/python3 macos/test.py "$app" --only WindowCaptureTests`. This extra suite creates and captures its own temporary test window without audio.

Fixtures use synthetic files, local loopback or simulated input. Before a public release, test real microphone and system-audio routing, display and window capture, phone pairing and disconnect on physical devices, translation packs, service availability, permission refusal and macOS 15. Use disposable files for any Trash or move tests.

## Source layout

- `macos/Sources` holds the SwiftUI app and platform services. `Catalog.swift` maps each active tool ID to a panel. `Router.swift` constructs that panel.
- `src/mac_main.rs` implements the conversion CLI and cancellation. `src/engine/mac_tools.rs` resolves tools and data in the bundle. Swift passes arguments individually to the CLI.
- `macos/Tests` and `macos/test.py` run offline fixtures. Build products stay under `dist` or in the selected output directory.

The original [MIT license](../LICENSE) and [third-party notices](../THIRD_PARTY.md) apply.
