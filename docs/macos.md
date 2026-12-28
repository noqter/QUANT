# QUANT on macOS (beta)

The macOS build is the QUANT interface itself, not a new one. It compiles the
same `layout.rs`, `tools.rs`, `controls.rs`, tool catalog and conversion engine
as the Windows application. What Windows does through Win32 is done with macOS
frameworks in `src/macos/`. It is a separate binary, `quant-mac`, so the Windows
and Linux applications stay as they are.

All 103 tools have a macOS implementation. Some work differently; see
[Limits](#limits).

## Build

Requirements: macOS 14.4 or later, the Xcode command line tools
(`xcode-select --install`) and stable Rust.

```sh
packaging/macos/bundle.sh
open target/QUANT.app
```

Add `debug` for a quick unoptimized build, `zip` or `dmg` for an archive with its
SHA-256. `universal` makes one app for Apple silicon and Intel, after
`rustup target add aarch64-apple-darwin x86_64-apple-darwin`. Always name the
binary when you use cargo directly (`cargo build --bin quant-mac`): a plain
`cargo build` also tries to build the Windows application.

### Signing

`QUANT_SIGN_IDENTITY` picks the signing identity. Without it a release build gets
an ad-hoc signature: it runs, but macOS asks for the permissions again after every
rebuild and the in-app updater refuses it. Start the app from Finder. Started from
a terminal, it asks for permissions in the name of the terminal.

The updater looks for a release asset called `QUANT-macOS.zip`. A release that has
none is simply not offered on a Mac. If you distribute a fork, change the bundle
identifier in `packaging/macos/Info.plist`.

### Tests

```sh
QUANT_QUIET=1 cargo test --lib --bin quant-mac
node --test ui/macos/update.test.cjs ui/macos/camera.test.cjs
```

`QUANT_QUIET=1` also works with the app. It then never takes the focus and never
asks for a permission. Tests that need real devices or permissions are `ignored`.

## Permissions

The guide on the first start asks for them one by one and shows what each is for.

- **Screen & System Audio Recording**: clips, recording, screenshots, OCR,
  translation, Virtual Display, Wi-Fi Speaker and the app mixer.
- **Accessibility**: auto clicker and Remote Touchpad.
- **Input Monitoring**: shortcuts with function keys alone and with mouse buttons.
- **Microphone**: voice recording and the voice changer.

## Runtime tools

QUANT looks into the app bundle, `~/Library/Application Support/QUANT/tools`,
`PATH` and the Homebrew folders. `packaging/macos/tools.sh` downloads the pinned
Node.js and yt-dlp for a package that needs nothing else and checks them against
`packaging/macos/tools.sha256`. ONNX Runtime 1.22.0 has no published hash, so the
script refuses it until you add one. FFmpeg publishes no macOS binaries.

| Tool | Needed for | Homebrew |
| --- | --- | --- |
| `ffmpeg`, `ffprobe` | conversions, playback of some formats | `ffmpeg-full` (the plain `ffmpeg` cannot make WebP, OGG, OGV and AVIF) |
| `yt-dlp` | downloads | `yt-dlp` |
| `node` | phone tools, File link, translator | `node` |
| `libonnxruntime.dylib` | Voice Split | `onnxruntime` |
| `photorec` | Restore | `testdisk` |
| `gs`, `soffice` | some document conversions | `ghostscript`, `libreoffice` |

OCR, PDF pages and background removal use Vision and PDFKit and need nothing.

## How the system parts work

- **Recording, clipping, screenshots**: ScreenCaptureKit and the hardware encoders
  of VideoToolbox. Clipping keeps running in the background and in full screen.
- **Limiter**: `dummynet` and `pf`, both part of macOS, for the whole Mac or one
  app. It asks for the administrator password. The rule goes away with QUANT, also
  after a crash.
- **App mixer**: process taps of Core Audio, volume per app above 100 % included.
- **Menu bar panel**: a click on the icon opens a small QUANT window with the
  mixer, an output for each app, recording and all tools. It is native, takes the
  colours and the glass of the main window and works while that one is hidden. The
  right button opens the plain menu. `src/macos/bar.rs` describes the
  page, `src/macos/native/bar.mm` draws it.
- **QUANT Microphone**: a microphone other apps can choose, for the voice changer
  and for the phone as a microphone. It is a process tap too, so no driver is
  installed.
- **Anti screen share**: a black window over every display. On the screen it shows
  the live desktop in a layer that macOS keeps out of captures, so a recording or a
  shared screen gets only the black.
- **Display colour**: the transfer table of the display, vibrance through a filter
  layer.
- **Phone tools**: the same Node.js relay and pages, in `ui/macos/` with less delay
  and without a new certificate warning for a reused link.

### Virtual Camera

Pair on the same Wi-Fi and tap **Start** on the phone. On a Full HD camera,
**Auto** starts at 720p and can rise to 1080p. The numbered buttons set a
maximum resolution. The sender aims for 30 FPS, reducing bitrate and then
resolution when frames back up. Both devices show the codec, stream dimensions,
frame rate and video bitrate. The Mac preview is scaled to fit the window.

The phone sends H.264 over the paired HTTPS connection when WebCodecs supports
it. VideoToolbox decodes it on the Mac. After a lost upload the phone sends
a fresh keyframe. If H.264 remains unavailable, both devices show the reason
for switching to adaptive JPEG. After a temporary failure the phone can retry
H.264 once as the connection recovers. Stop and start to retry manually.

In OBS, use **Copy OBS URL** to add a Browser source on the same Mac.
The local feed stays MJPEG at the received resolution for both codecs.

## Limits

- The limiter covers incoming traffic only. For one app it follows the open ports,
  so a very short connection can slip through.
- Restore needs PhotoRec and cannot read the system disk.
- Vibrance and extra saturation are not available on every Mac. The tool says so.
- AI voices need [w-okada](https://github.com/w-okada/voice-changer), as on Windows.
- Virtual Display lowers its resolution while things move on a slow Wi-Fi.
- Virtual Display adds its monitor with a private macOS class. If a macOS update
  removes it, only existing monitors can be shown on the phone.

## Source layout

- `src/macos_main.rs`: entry point, an empty program on other systems
- `src/macos/app.rs`: the application, the counterpart of `src/main.rs`
- `src/macos/*.rs`: tools whose Windows version is built on Win32
- `src/macos/mac/`: safe Rust functions over the native code
- `src/macos/native/`: Objective-C++, the only code that calls macOS directly
- `ui/macos/`: phone relay, phone page and updater of the macOS build
- everything else in `src/` is shared; differences are behind
  `target_os = "macos"`

Preferences are in `~/Library/Application Support/QUANT`, files in `~/Downloads/QUANT` unless
you choose another folder.
